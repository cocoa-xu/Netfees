import AppKit
import NetFeesCore
import ServiceManagement
import UniformTypeIdentifiers

@MainActor
final class UsageModel {
    let unifi: UniFiModel
    private(set) var ledger: Ledger
    private(set) var now = Date()
    private(set) var rate = Traffic()
    private(set) var interfaces: [String] = []
    private(set) var error: String?
    private(set) var applicationLedger = ApplicationLedger(timeZoneIdentifier: TimeZone.current.identifier)
    private(set) var applicationRates: [String: Traffic] = [:]
    private(set) var applicationStatus = "Connecting to application counters…"
    private(set) var applicationRevision: UInt64 = 0
    private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled

    private let store: LedgerStore
    private let applicationStoreURL: URL
    private let applicationMeter = ApplicationMeter()
    private let saveQueue = DispatchQueue(label: "moe.uwucocoa.Netfees.storage", qos: .utility)
    private var applicationCanSave = true
    private var applicationStorageError: String?
    private var nextApplicationAttempt = Date.distantPast
    private var lastApplicationSample = Date.distantPast
    private var applicationIcons: [String: NSImage] = [:]
    private var isRunning = false
    private var isSleeping = false
    private var isPanelVisible = false
    private var isShowingUniFi = false
    private var tracker = CounterTracker()
    private var previousDate: Date?
    private var timer: Timer?
    private var currentTimerInterval: TimeInterval = 0
    private var lastLedgerSave = Date.distantPast
    private var lastApplicationSave = Date.distantPast
    private var ledgerDirty = false
    private var applicationLedgerDirty = false
    private var canSave = true
    private var storageError: String?
    var onUpdate: (() -> Void)?

    init(directory: URL? = nil) {
        let root = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("NetFees", isDirectory: true)
        unifi = UniFiModel(directory: root)
        store = LedgerStore(url: root.appendingPathComponent("ledger.json"))
        applicationStoreURL = root.appendingPathComponent("applications.json")
        do {
            ledger = try store.load()
        } catch {
            ledger = Ledger()
            canSave = false
            storageError = "History could not be read. The original file is preserved. This session will not be saved."
        }
        ledger.ensureDay(now)
        error = storageError
        do {
            if FileManager.default.fileExists(atPath: applicationStoreURL.path) {
                applicationLedger = try JSONDecoder().decode(ApplicationLedger.self, from: Data(contentsOf: applicationStoreURL))
                guard applicationLedger.version == 1 else { throw CocoaError(.fileReadUnknown) }
            } else {
                applicationLedger = ApplicationLedger(timeZoneIdentifier: ledger.timeZoneIdentifier)
            }
        } catch {
            applicationLedger = ApplicationLedger(timeZoneIdentifier: ledger.timeZoneIdentifier)
            applicationCanSave = false
            applicationStorageError = "App history could not be read. The original file is preserved."
        }
        applicationMeter.onSample = { [weak self] applications, start, end in
            self?.recordApplications(applications, from: start, to: end)
        }
        applicationMeter.onFailure = { [weak self] in
            guard let self else { return }
            self.applicationRates = [:]
            self.applicationStatus = "Application counters unavailable. Retrying automatically."
            self.applicationRevision &+= 1
            self.nextApplicationAttempt = Date().addingTimeInterval(30)
            if self.isPanelVisible && !self.isShowingUniFi { self.onUpdate?() }
        }
        unifi.onUpdate = { [weak self] in
            guard let self else { return }
            self.reconcileTimer()
            self.onUpdate?()
        }
    }

    var today: DailyRecord { ledger.record(on: now) }
    var totalFee: Decimal { ledger.records.values.reduce(0) { $0 + $1.fee } + (ledger.includedInitialImport?.fee ?? 0) }
    var pendingInitialImport: InitialTrafficImport? {
        canSave && ledger.initialImportDecision == .pending ? ledger.initialImport : nil
    }
    var lastWeekDays: [String] {
        (0..<7).reversed().compactMap { offset in
            ledger.calendar.date(byAdding: .day, value: -offset, to: now).map { ledger.dayKey($0) }
        }
    }
    var lastWeek: [DailyRecord] { lastWeekDays.compactMap { ledger.records[$0] } }

    func setVisibility(panelVisible: Bool, showingUniFi: Bool) {
        let localBecameVisible = panelVisible && !showingUniFi && (!isPanelVisible || isShowingUniFi)
        isPanelVisible = panelVisible
        isShowingUniFi = showingUniFi
        unifi.setVisibility(detailVisible: panelVisible && showingUniFi)
        reconcileTimer()
        if localBecameVisible { sample() }
    }

    private var desiredTimerInterval: TimeInterval {
        if isPanelVisible && !isShowingUniFi { return 1 }
        return unifi.showsInMenuBar ? 5 : 2
    }

    private func reconcileTimer() {
        guard isRunning, !isSleeping else {
            timer?.invalidate()
            timer = nil
            currentTimerInterval = 0
            return
        }
        let target = desiredTimerInterval
        guard timer == nil || currentTimerInterval != target else { return }
        timer?.invalidate()
        currentTimerInterval = target
        let scheduled = Timer.scheduledTimer(withTimeInterval: target, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sample() }
        }
        scheduled.tolerance = target * 0.2
        RunLoop.main.add(scheduled, forMode: .common)
        timer = scheduled
    }

    func start() {
        isRunning = true
        unifi.start()
        sample()
        reconcileTimer()
    }

    func sample() {
        let date = Date()
        let previousDay = ledger.dayKey(now)
        var shouldNotifyUI = false
        do {
            let counters = try NetworkCounters.read()
            let hadInitialImport = ledger.initialImport != nil
            if !counters.isEmpty {
                let total = counters.values.reduce(into: Traffic()) {
                    $0.received += $1.traffic.received
                    $0.sent += $1.traffic.sent
                }
                ledger.prepareInitialImport(total, at: date)
                if !hadInitialImport, ledger.initialImport != nil {
                    ledgerDirty = true
                    shouldNotifyUI = true
                }
            }
            let delta = tracker.sample(counters)
            if let previousDate, date > previousDate {
                let seconds = date.timeIntervalSince(previousDate)
                ledger.add(delta, from: previousDate, to: date)
                if delta.received > 0 || delta.sent > 0 { ledgerDirty = true }
                let maxRateWindow = max(6.0, currentTimerInterval * 2.5)
                let newRate = seconds < maxRateWindow
                    ? Traffic(received: UInt64(Double(delta.received) / seconds),
                              sent: UInt64(Double(delta.sent) / seconds))
                    : Traffic()
                if newRate != rate { shouldNotifyUI = true }
                rate = newRate
            }
            previousDate = date
            let sortedInterfaces = counters.keys.sorted()
            if sortedInterfaces != interfaces {
                interfaces = sortedInterfaces
                shouldNotifyUI = true
            }
            now = date
            let newDay = ledger.dayKey(date)
            if ledger.records[newDay] == nil {
                ledger.ensureDay(date)
                ledgerDirty = true
                shouldNotifyUI = true
            }
            if error != storageError {
                error = storageError
                shouldNotifyUI = true
            }
            if delta.received > 0 || delta.sent > 0 || previousDay != newDay {
                shouldNotifyUI = true
            }
            let dayChanged = previousDay != newDay
            if dayChanged {
                saveAsync(saveLedger: true, saveApplications: applicationLedgerDirty)
            } else {
                let writeLedger = ledgerDirty && date.timeIntervalSince(lastLedgerSave) >= 30
                let writeApps = applicationLedgerDirty && date.timeIntervalSince(lastApplicationSave) >= 60
                if writeLedger || writeApps {
                    saveAsync(saveLedger: writeLedger, saveApplications: writeApps)
                }
            }
        } catch {
            self.error = "Traffic counters unavailable. Retrying automatically."
            rate = Traffic()
            now = date
            shouldNotifyUI = true
        }
        if applicationMeter.isRunning, date.timeIntervalSince(applicationMeter.lastSnapshotAt) > 12 {
            applicationMeter.stop()
            applicationRates = [:]
            applicationStatus = "Application counters unavailable. Retrying automatically."
            applicationRevision &+= 1
            nextApplicationAttempt = date.addingTimeInterval(10)
            if isPanelVisible && !isShowingUniFi { shouldNotifyUI = true }
        }
        if isRunning, !isSleeping, !applicationMeter.isRunning, date >= nextApplicationAttempt {
            nextApplicationAttempt = date.addingTimeInterval(30)
            do { try applicationMeter.start() }
            catch {
                applicationStatus = "Application counters unavailable. Retrying automatically."
                if isPanelVisible && !isShowingUniFi { shouldNotifyUI = true }
            }
        }
        if date.timeIntervalSince(lastApplicationSample) > 8, !applicationRates.isEmpty {
            applicationRates = [:]
            applicationRevision &+= 1
            if isPanelVisible && !isShowingUniFi { shouldNotifyUI = true }
        }
        if shouldNotifyUI, (isPanelVisible || !unifi.showsInMenuBar || pendingInitialImport != nil) {
            onUpdate?()
        }
    }

    func resolveInitialImport(include: Bool) {
        ledger.resolveInitialImport(include: include)
        ledgerDirty = true
        save()
        onUpdate?()
    }

    func applications(on day: String) -> [ApplicationUsageRow] {
        let isToday = day == today.id
        return applicationLedger.applications.values.compactMap { history in
            guard let record = history.ledger.records[day], record.downloadBytes > 0 || record.uploadBytes > 0 else { return nil }
            return ApplicationUsageRow(identity: history.identity, record: record,
                                       rate: isToday ? applicationRates[history.identity.id] ?? Traffic() : Traffic())
        }.sorted {
            if $0.record.downloadBytes != $1.record.downloadBytes { return $0.record.downloadBytes > $1.record.downloadBytes }
            return $0.identity.name.localizedStandardCompare($1.identity.name) == .orderedAscending
        }
    }

    func icon(for identity: ApplicationIdentity) -> NSImage {
        if let cached = applicationIcons[identity.id] { return cached }
        let icon = identity.bundlePath.map { NSWorkspace.shared.icon(forFile: $0) }
            ?? NSImage(systemSymbolName: "terminal", accessibilityDescription: nil)!
        applicationIcons[identity.id] = icon
        return icon
    }

    private func recordApplications(_ applications: [ApplicationTraffic], from start: Date, to end: Date) {
        let targetStatus = applicationStorageError ?? "Live · highest cost first"
        if applications.isEmpty, applicationRates.isEmpty, applicationStatus == targetStatus {
            return
        }
        let seconds = end.timeIntervalSince(start)
        var rates: [String: Traffic] = [:]
        rates.reserveCapacity(applications.count)
        for application in applications {
            applicationLedger.add(application.traffic, for: application.identity, from: start, to: end)
            applicationLedgerDirty = true
            if seconds > 0, seconds < 8 {
                rates[application.identity.id] = Traffic(received: UInt64(Double(application.traffic.received) / seconds),
                                                       sent: UInt64(Double(application.traffic.sent) / seconds))
            }
        }
        applicationRates = rates
        lastApplicationSample = end
        applicationStatus = targetStatus
        applicationRevision &+= 1
        if isPanelVisible && !isShowingUniFi {
            onUpdate?()
        }
    }

    private func saveAsync(saveLedger: Bool, saveApplications: Bool) {
        let now = Date()
        let ledgerSnapshot: Ledger?
        if saveLedger, canSave {
            ledgerSnapshot = ledger
            ledgerDirty = false
            lastLedgerSave = now
        } else {
            ledgerSnapshot = nil
        }
        let appSnapshot: ApplicationLedger?
        if saveApplications, applicationCanSave {
            appSnapshot = applicationLedger
            applicationLedgerDirty = false
            lastApplicationSave = now
        } else {
            appSnapshot = nil
        }
        guard ledgerSnapshot != nil || appSnapshot != nil else { return }
        let ledgerStore = store
        let appURL = applicationStoreURL
        saveQueue.async { [weak self] in
            var ledgerFailed = false
            if let ledgerSnapshot {
                do { try ledgerStore.save(ledgerSnapshot) }
                catch { ledgerFailed = true }
            }
            var appFailed = false
            if let appSnapshot {
                do {
                    let encoder = JSONEncoder()
                    try FileManager.default.createDirectory(at: appURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try encoder.encode(appSnapshot).write(to: appURL, options: .atomic)
                } catch {
                    appFailed = true
                }
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if ledgerSnapshot != nil {
                    if ledgerFailed {
                        self.ledgerDirty = true
                        self.storageError = "History could not be saved. Check available disk space and folder permissions."
                        self.error = self.storageError
                    } else {
                        self.storageError = nil
                    }
                }
                if appSnapshot != nil {
                    if appFailed {
                        self.applicationLedgerDirty = true
                        self.applicationStorageError = "App history could not be saved."
                        self.applicationStatus = self.applicationStorageError!
                    } else {
                        self.applicationStorageError = nil
                    }
                }
            }
        }
    }

    func save() {
        let now = Date()
        let ledgerSnapshot = canSave ? ledger : nil
        let appSnapshot = applicationCanSave ? applicationLedger : nil
        if ledgerSnapshot != nil {
            ledgerDirty = false
            lastLedgerSave = now
        }
        if appSnapshot != nil {
            applicationLedgerDirty = false
            lastApplicationSave = now
        }
        let ledgerStore = store
        let appURL = applicationStoreURL
        var ledgerFailed = false
        var appFailed = false
        saveQueue.sync {
            if let ledgerSnapshot {
                do { try ledgerStore.save(ledgerSnapshot) }
                catch { ledgerFailed = true }
            }
            if let appSnapshot {
                do {
                    let encoder = JSONEncoder()
                    try FileManager.default.createDirectory(at: appURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try encoder.encode(appSnapshot).write(to: appURL, options: .atomic)
                } catch {
                    appFailed = true
                }
            }
        }
        if ledgerSnapshot != nil {
            if ledgerFailed {
                ledgerDirty = true
                storageError = "History could not be saved. Check available disk space and folder permissions."
                self.error = storageError
            } else {
                storageError = nil
            }
        }
        if appSnapshot != nil {
            if appFailed {
                applicationLedgerDirty = true
                applicationStorageError = "App history could not be saved."
                applicationStatus = applicationStorageError!
            } else {
                applicationStorageError = nil
            }
        }
    }

    func stop() {
        isRunning = false
        unifi.stop()
        timer?.invalidate()
        timer = nil
        currentTimerInterval = 0
        applicationMeter.stop()
        sample()
        save()
    }

    func prepareForSleep() {
        isSleeping = true
        unifi.stop()
        timer?.invalidate()
        timer = nil
        currentTimerInterval = 0
        sample()
        applicationMeter.stop()
        applicationRates = [:]
        save()
        onUpdate?()
    }

    func wake() {
        isSleeping = false
        unifi.start()
        unifi.setVisibility(detailVisible: isPanelVisible && isShowingUniFi)
        nextApplicationAttempt = .distantPast
        sample()
        reconcileTimer()
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        defer { onUpdate?() }
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            launchAtLogin = SMAppService.mainApp.status == .enabled
            if SMAppService.mainApp.status == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
            }
        } catch {
            self.error = "Login item could not be updated: \(error.localizedDescription)"
        }
    }

    func revealHistory() {
        NSWorkspace.shared.activateFileViewerSelecting([store.url])
    }

    func exportCSV() {
        defer { onUpdate?() }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "NetFees-\(ledger.dayKey(now)).csv"
        panel.title = "Export network usage and costs"
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            do { try ledger.csv.write(to: url, atomically: true, encoding: .utf8) }
            catch { self.error = "Export failed: \(error.localizedDescription)" }
        }
    }
}

struct ApplicationUsageRow: Identifiable {
    let identity: ApplicationIdentity
    let record: DailyRecord
    let rate: Traffic
    var id: String { identity.id }
}

enum Display {
    static func bytes(_ bytes: UInt64) -> String {
        let value = Double(bytes)
        for (threshold, unit) in [(1e12, "TB"), (1e9, "GB"), (1e6, "MB"), (1e3, "KB")] {
            if value >= threshold {
                return String(format: value / threshold >= 100 ? "%.0f %@" : "%.2f %@", value / threshold, unit)
            }
        }
        return "\(bytes) B"
    }

    static func euros(_ amount: Decimal, precise: Bool = false) -> String {
        let value = NSDecimalNumber(decimal: amount).doubleValue
        return String(format: precise && value < 1 ? "€%.4f" : "€%.2f", value)
    }

    static func applicationEuros(_ amount: Decimal) -> String {
        let value = NSDecimalNumber(decimal: amount).doubleValue
        return String(format: value < 0.01 ? "€%.6f" : value < 1 ? "€%.4f" : "€%.2f", value)
    }
}
