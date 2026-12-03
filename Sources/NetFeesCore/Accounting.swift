import Foundation

public enum Tariff {
    public static let eurosPerGB = Decimal(string: "0.055")!
    public static func fee(downloadBytes: UInt64) -> Decimal {
        Decimal(downloadBytes) / 1_000_000_000 * eurosPerGB
    }
}

public struct Traffic: Codable, Equatable, Sendable {
    public var received: UInt64
    public var sent: UInt64

    public init(received: UInt64 = 0, sent: UInt64 = 0) {
        self.received = received
        self.sent = sent
    }
}

public struct InterfaceCounter: Equatable, Sendable {
    public var index: UInt16
    public var traffic: Traffic

    public init(index: UInt16, received: UInt64, sent: UInt64) {
        self.index = index
        traffic = Traffic(received: received, sent: sent)
    }
}

public struct CounterTracker {
    private var previous: [String: InterfaceCounter] = [:]

    public init() {}

    public mutating func sample(_ counters: [String: InterfaceCounter]) -> Traffic {
        defer { previous = counters }
        var delta = Traffic()
        for (name, current) in counters {
            guard let old = previous[name], old.index == current.index else { continue }
            // A lower counter means a reset, not unsigned wraparound or new traffic.
            if current.traffic.received >= old.traffic.received {
                delta.received += current.traffic.received - old.traffic.received
            }
            if current.traffic.sent >= old.traffic.sent {
                delta.sent += current.traffic.sent - old.traffic.sent
            }
        }
        return delta
    }
}

public struct DailyRecord: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var downloadBytes: UInt64
    public var uploadBytes: UInt64
    public var observedSeconds: TimeInterval

    public var fee: Decimal { Tariff.fee(downloadBytes: downloadBytes) }

    public init(id: String, downloadBytes: UInt64 = 0, uploadBytes: UInt64 = 0,
                observedSeconds: TimeInterval = 0) {
        self.id = id
        self.downloadBytes = downloadBytes
        self.uploadBytes = uploadBytes
        self.observedSeconds = observedSeconds
    }
}

private final class DayKeyCache: @unchecked Sendable {
    static let shared = DayKeyCache()

    private struct Entry {
        let calendar: Calendar
        var interval: DateInterval?
        var key: String?
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    func calendar(for timeZoneIdentifier: String) -> Calendar {
        lock.withLock {
            if let entry = entries[timeZoneIdentifier] { return entry.calendar }
            let calendar = Self.makeCalendar(timeZoneIdentifier)
            entries[timeZoneIdentifier] = Entry(calendar: calendar)
            return calendar
        }
    }

    func dayInfo(for date: Date, timeZoneIdentifier: String) -> (interval: DateInterval, key: String)? {
        lock.withLock {
            var entry = entries[timeZoneIdentifier] ?? Entry(calendar: Self.makeCalendar(timeZoneIdentifier))
            if let interval = entry.interval, let key = entry.key,
               date >= interval.start, date < interval.end {
                return (interval, key)
            }
            guard let interval = entry.calendar.dateInterval(of: .day, for: date) else { return nil }
            let parts = entry.calendar.dateComponents([.year, .month, .day], from: date)
            guard let year = parts.year, let month = parts.month, let day = parts.day else { return nil }
            let key = Self.formatDayKey(year: year, month: month, day: day)
            entry.interval = interval
            entry.key = key
            entries[timeZoneIdentifier] = entry
            return (interval, key)
        }
    }

    func dayKey(for date: Date, timeZoneIdentifier: String) -> String {
        if let info = dayInfo(for: date, timeZoneIdentifier: timeZoneIdentifier) {
            return info.key
        }
        let cal = calendar(for: timeZoneIdentifier)
        let parts = cal.dateComponents([.year, .month, .day], from: date)
        return Self.formatDayKey(year: parts.year!, month: parts.month!, day: parts.day!)
    }

    private static func makeCalendar(_ timeZoneIdentifier: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timeZoneIdentifier) ?? .gmt
        return calendar
    }

    private static func formatDayKey(year: Int, month: Int, day: Int) -> String {
        let y = max(0, year)
        let m = max(0, month)
        let d = max(0, day)
        let bytes: [UInt8] = [
            UInt8(48 + (y / 1000) % 10),
            UInt8(48 + (y / 100) % 10),
            UInt8(48 + (y / 10) % 10),
            UInt8(48 + y % 10),
            UInt8(ascii: "-"),
            UInt8(48 + (m / 10) % 10),
            UInt8(48 + m % 10),
            UInt8(ascii: "-"),
            UInt8(48 + (d / 10) % 10),
            UInt8(48 + d % 10)
        ]
        if y >= 10000 {
            return String(format: "%04d-%02d-%02d", year, month, day)
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

public struct Ledger: Codable, Sendable {
    public var version = 1
    public var startedAt: Date
    public var timeZoneIdentifier: String
    public private(set) var records: [String: DailyRecord] = [:]
    public private(set) var initialImportDecision: InitialImportDecision?
    public private(set) var initialImport: InitialTrafficImport?

    public init(startedAt: Date = Date(), timeZone: TimeZone = .current, offerInitialImport: Bool = true) {
        self.startedAt = startedAt
        timeZoneIdentifier = timeZone.identifier
        initialImportDecision = offerInitialImport ? .pending : nil
    }

    public var calendar: Calendar {
        DayKeyCache.shared.calendar(for: timeZoneIdentifier)
    }

    public func dayKey(_ date: Date) -> String {
        DayKeyCache.shared.dayKey(for: date, timeZoneIdentifier: timeZoneIdentifier)
    }

    public func record(on date: Date) -> DailyRecord {
        let key = dayKey(date)
        return records[key] ?? DailyRecord(id: key)
    }

    public var sortedRecords: [DailyRecord] {
        records.values.sorted { $0.id > $1.id }
    }

    public mutating func ensureDay(_ date: Date) {
        let key = dayKey(date)
        if records[key] == nil { records[key] = DailyRecord(id: key) }
    }

    public mutating func prepareInitialImport(_ traffic: Traffic, at date: Date) {
        guard initialImportDecision == .pending, initialImport == nil else { return }
        initialImport = InitialTrafficImport(capturedAt: date, traffic: traffic)
    }

    public mutating func resolveInitialImport(include: Bool) {
        guard initialImportDecision == .pending, initialImport != nil else { return }
        initialImportDecision = include ? .included : .declined
    }

    public var includedInitialImport: InitialTrafficImport? {
        initialImportDecision == .included ? initialImport : nil
    }

    public mutating func add(_ traffic: Traffic, from start: Date, to end: Date) {
        guard end > start else { return }
        let duration = end.timeIntervalSince(start)
        var cursor = start
        var remaining = traffic
        while cursor < end {
            guard let info = DayKeyCache.shared.dayInfo(for: cursor, timeZoneIdentifier: timeZoneIdentifier) else { break }
            let boundary = min(info.interval.end, end)
            let seconds = boundary.timeIntervalSince(cursor)
            let final = boundary == end
            let received = final ? remaining.received : min(remaining.received, UInt64(Double(traffic.received) * seconds / duration))
            let sent = final ? remaining.sent : min(remaining.sent, UInt64(Double(traffic.sent) * seconds / duration))
            let key = info.key
            var record = records[key] ?? DailyRecord(id: key)
            record.downloadBytes += received
            record.uploadBytes += sent
            record.observedSeconds += seconds
            records[key] = record
            remaining.received -= received
            remaining.sent -= sent
            cursor = boundary
        }
        ensureDay(end)
    }

    public var csv: String {
        let header = "date,download_bytes,upload_bytes,cost_eur,rate_eur_per_GB,time_zone,observed_seconds,record_type,captured_at"
        var rows = sortedRecords.map {
            "\($0.id),\($0.downloadBytes),\($0.uploadBytes),\(NSDecimalNumber(decimal: $0.fee).stringValue),0.055,\(timeZoneIdentifier),\(Int($0.observedSeconds)),daily,"
        }
        if let imported = includedInitialImport {
            rows.append("unknown,\(imported.traffic.received),\(imported.traffic.sent),\(NSDecimalNumber(decimal: imported.fee).stringValue),0.055,\(timeZoneIdentifier),0,initial_import,\(ISO8601DateFormatter().string(from: imported.capturedAt))")
        }
        return ([header] + rows).joined(separator: "\n") + "\n"
    }
}

public enum InitialImportDecision: String, Codable, Sendable {
    case pending, included, declined
}

public struct InitialTrafficImport: Codable, Equatable, Sendable {
    public let capturedAt: Date
    public let traffic: Traffic
    public var fee: Decimal { Tariff.fee(downloadBytes: traffic.received) }
}

public struct LedgerStore: Sendable {
    public let url: URL
    public init(url: URL) { self.url = url }

    public func load() throws -> Ledger {
        guard FileManager.default.fileExists(atPath: url.path) else { return Ledger() }
        let ledger = try JSONDecoder().decode(Ledger.self, from: Data(contentsOf: url))
        guard ledger.version == 1 else { throw CocoaError(.fileReadUnknown) }
        return ledger
    }

    public func save(_ ledger: Ledger) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(ledger).write(to: url, options: .atomic)
    }
}
