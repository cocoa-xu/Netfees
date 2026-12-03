import AppKit
import Darwin
import NetFeesCore

struct ApplicationTraffic: Sendable {
    let identity: ApplicationIdentity
    var traffic: Traffic
}

@MainActor
final class ApplicationMeter {
    var onSample: (([ApplicationTraffic], Date, Date) -> Void)?
    var onFailure: (() -> Void)?
    private var process: Process?
    private var inputWrite: FileHandle?
    private var worker: NettopWorker?
    private var generation = UUID()
    private(set) var lastSnapshotAt = Date.distantPast

    var isRunning: Bool { process?.isRunning == true }

    func start() throws {
        guard !isRunning else { return }
        generation = UUID()
        let generation = generation
        let task = Process()
        var master: Int32 = -1
        var slave: Int32 = -1
        guard openpty(&master, &slave, nil, nil, nil) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var masterOwnedByWorker = false
        defer { if !masterOwnedByWorker, master >= 0 { Darwin.close(master) } }

        let writer = FileHandle(fileDescriptor: slave, closeOnDealloc: true)
        defer { try? writer.close() }

        // nettop attaches a kqueue read source to stdin even with -L 0. Passing /dev/null
        // causes an infinite EOF spin (~135% CPU). Keep a silent open pipe on stdin instead.
        let inputPipe = Pipe()
        let inputRead = inputPipe.fileHandleForReading
        let inputWrite = inputPipe.fileHandleForWriting
        defer { try? inputRead.close() }

        var attributes = termios()
        let masterFlags = fcntl(master, F_GETFL)
        guard masterFlags >= 0,
              fcntl(master, F_SETFL, masterFlags | O_NONBLOCK) == 0,
              fcntl(master, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(slave, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(inputWrite.fileDescriptor, F_SETFD, FD_CLOEXEC) == 0,
              tcgetattr(slave, &attributes) == 0 else {
            try? inputWrite.close()
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        cfmakeraw(&attributes)
        guard tcsetattr(slave, TCSANOW, &attributes) == 0 else {
            try? inputWrite.close()
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        task.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
        task.arguments = ["-P", "-L", "0", "-s", "2", "-n", "-d", "-x", "-t", "external", "-J", "bytes_in,bytes_out"]
        // A terminal keeps nettop line-buffered instead of delaying several CSV frames.
        task.standardOutput = writer
        task.standardInput = inputRead
        task.standardError = FileHandle.nullDevice
        task.terminationHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == generation else { return }
                self.onFailure?()
            }
        }
        do {
            try task.run()
            let nettopWorker = NettopWorker(masterFD: master) { [weak self] applications, start, end, observedAt in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == generation else { return }
                    self.lastSnapshotAt = observedAt
                    if let start, let end {
                        self.onSample?(applications, start, end)
                    }
                }
            }
            masterOwnedByWorker = true
            process = task
            self.inputWrite = inputWrite
            worker = nettopWorker
            lastSnapshotAt = Date()
            nettopWorker.start()
        } catch {
            try? inputWrite.close()
            throw error
        }
    }

    func stop() {
        generation = UUID()
        process?.terminationHandler = nil
        if process?.isRunning == true { process?.terminate() }
        worker?.stop()
        try? inputWrite?.close()
        process = nil
        inputWrite = nil
        worker = nil
    }
}

private final class NettopWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "moe.uwucocoa.Netfees.nettop", qos: .utility)
    private let masterFD: Int32
    private let onFrame: @Sendable ([ApplicationTraffic], Date?, Date?, Date) -> Void
    private var source: DispatchSourceRead?
    private var buffer = [UInt8](repeating: 0, count: 65_536)
    private var parser = NettopParser()
    private var previousDate: Date?
    private var identities = ApplicationIdentityResolver()
    private var stopped = false

    init(masterFD: Int32, onFrame: @escaping @Sendable ([ApplicationTraffic], Date?, Date?, Date) -> Void) {
        self.masterFD = masterFD
        self.onFrame = onFrame
    }

    func start() {
        queue.async { [self] in
            guard !stopped else {
                Darwin.close(masterFD)
                return
            }
            let readSource = DispatchSource.makeReadSource(fileDescriptor: masterFD, queue: queue)
            readSource.setEventHandler { [weak self] in
                self?.drainReadableBytes()
            }
            let fd = masterFD
            readSource.setCancelHandler {
                Darwin.close(fd)
            }
            source = readSource
            readSource.resume()
        }
    }

    func stop() {
        queue.async { [self] in
            guard !stopped else { return }
            stopped = true
            if let source {
                source.cancel()
                self.source = nil
            } else {
                Darwin.close(masterFD)
            }
        }
    }

    private func drainReadableBytes() {
        guard !stopped else { return }
        while true {
            let count = buffer.withUnsafeMutableBytes { ptr in
                Darwin.read(masterFD, ptr.baseAddress, ptr.count)
            }
            if count > 0 {
                let data = buffer.withUnsafeBytes { Data(bytes: $0.baseAddress!, count: count) }
                processChunk(data, at: Date())
            } else if count == 0 {
                source?.cancel()
                source = nil
                stopped = true
                return
            } else {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { return }
                source?.cancel()
                source = nil
                stopped = true
                return
            }
        }
    }

    private func processChunk(_ data: Data, at date: Date) {
        for snapshot in parser.append(data, at: date) {
            let previous = previousDate
            previousDate = snapshot.capturedAt
            // nettop's first delta-mode frame contains pre-existing cumulative bytes.
            guard let previous, snapshot.capturedAt > previous else {
                onFrame([], nil, nil, date)
                continue
            }
            var applications: [String: ApplicationTraffic] = [:]
            for process in snapshot.processes where process.traffic.received > 0 || process.traffic.sent > 0 {
                let identity = identities.resolve(pid: process.pid, fallbackName: process.name, now: date)
                if var existing = applications[identity.id] {
                    existing.traffic.received += process.traffic.received
                    existing.traffic.sent += process.traffic.sent
                    applications[identity.id] = existing
                } else {
                    applications[identity.id] = ApplicationTraffic(identity: identity, traffic: process.traffic)
                }
            }
            onFrame(Array(applications.values), previous, snapshot.capturedAt, date)
        }
    }
}

private struct ApplicationIdentityResolver {
    private enum CachedIdentity {
        case verified(startSeconds: UInt64, startMicroseconds: UInt64, identity: ApplicationIdentity)
        case unprivileged(fallbackName: String, expiresAt: Date, identity: ApplicationIdentity)
    }

    private var cache: [Int32: CachedIdentity] = [:]
    private var bundleCache: [String: ApplicationIdentity] = [:]
    private var pathBuffer = [UInt8](repeating: 0, count: 4_096)

    mutating func resolve(pid: Int32, fallbackName: String, now: Date) -> ApplicationIdentity {
        let info = processInfo(pid)
        if let cached = cache[pid] {
            switch cached {
            case let .verified(startSeconds, startMicroseconds, identity):
                if let info, startSeconds == info.pbi_start_tvsec, startMicroseconds == info.pbi_start_tvusec {
                    return identity
                }
            case let .unprivileged(cachedName, expiresAt, identity):
                if info == nil, cachedName == fallbackName, now < expiresAt {
                    return identity
                }
            }
        }

        let executable = executableURL(pid)
        var currentPID = pid
        var visited = Set<Int32>()
        var bundleURL: URL?
        var currentExecutable = executable
        while currentPID > 1, visited.count < 20, visited.insert(currentPID).inserted {
            if let url = currentExecutable, let app = enclosingApplication(url) {
                bundleURL = app
                break
            }
            let currentInfo = currentPID == pid ? info : processInfo(currentPID)
            guard let parent = currentInfo?.pbi_ppid else { break }
            currentPID = Int32(parent)
            currentExecutable = executableURL(currentPID)
        }

        let identity: ApplicationIdentity
        if let bundleURL {
            if let cachedBundle = bundleCache[bundleURL.path] {
                identity = cachedBundle
            } else if let bundle = Bundle(url: bundleURL) {
                let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
                    ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String
                    ?? bundleURL.deletingPathExtension().lastPathComponent
                let resolved = ApplicationIdentity(
                    id: bundle.bundleIdentifier.map { "bundle:\($0)" } ?? "app:\(bundleURL.path)",
                    name: name, bundlePath: bundleURL.path)
                bundleCache[bundleURL.path] = resolved
                identity = resolved
            } else {
                identity = ApplicationIdentity(id: executable.map { "process:\($0.path)" } ?? "process:\(fallbackName)",
                                               name: executable?.lastPathComponent ?? fallbackName)
            }
        } else {
            identity = ApplicationIdentity(id: executable.map { "process:\($0.path)" } ?? "process:\(fallbackName)",
                                           name: executable?.lastPathComponent ?? fallbackName)
        }

        if let info {
            cache[pid] = .verified(startSeconds: info.pbi_start_tvsec,
                                   startMicroseconds: info.pbi_start_tvusec, identity: identity)
        } else {
            cache[pid] = .unprivileged(fallbackName: fallbackName,
                                       expiresAt: now.addingTimeInterval(60), identity: identity)
        }
        if cache.count > 2_000 { cache = cache.filter { kill($0.key, 0) == 0 || errno == EPERM } }
        return identity
    }

    private func processInfo(_ pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? info : nil
    }

    private mutating func executableURL(_ pid: Int32) -> URL? {
        let length = pathBuffer.withUnsafeMutableBytes { ptr in
            proc_pidpath(pid, ptr.baseAddress, UInt32(ptr.count))
        }
        guard length > 0 else { return nil }
        return URL(fileURLWithPath: String(decoding: pathBuffer.prefix(Int(length)), as: UTF8.self))
    }

    private func enclosingApplication(_ executable: URL) -> URL? {
        var path = URL(fileURLWithPath: "/", isDirectory: true)
        for component in executable.pathComponents.dropFirst() {
            path.appendPathComponent(component)
            if path.pathExtension == "app" { return path }
        }
        return nil
    }
}
