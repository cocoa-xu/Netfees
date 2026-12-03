import Foundation

public struct ApplicationIdentity: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let bundlePath: String?

    public init(id: String, name: String, bundlePath: String? = nil) {
        self.id = id
        self.name = name
        self.bundlePath = bundlePath
    }
}

public struct ApplicationHistory: Codable, Sendable {
    public var identity: ApplicationIdentity
    public var ledger: Ledger
}

public struct ApplicationLedger: Codable, Sendable {
    public var version = 1
    public let startedAt: Date
    public let timeZoneIdentifier: String
    public private(set) var applications: [String: ApplicationHistory] = [:]

    public init(startedAt: Date = Date(), timeZoneIdentifier: String) {
        self.startedAt = startedAt
        self.timeZoneIdentifier = timeZoneIdentifier
    }

    public mutating func add(_ traffic: Traffic, for identity: ApplicationIdentity, from start: Date, to end: Date) {
        guard traffic.received > 0 || traffic.sent > 0, end > start else { return }
        var history = applications[identity.id] ?? ApplicationHistory(identity: identity,
            ledger: Ledger(startedAt: start, timeZone: TimeZone(identifier: timeZoneIdentifier) ?? .gmt, offerInitialImport: false))
        history.identity = identity
        history.ledger.add(traffic, from: start, to: end)
        applications[identity.id] = history
    }
}

public struct ProcessTraffic: Equatable, Sendable {
    public let pid: Int32
    public let name: String
    public let traffic: Traffic
}

public struct ProcessTrafficSnapshot: Sendable {
    public let capturedAt: Date
    public let processes: [ProcessTraffic]
}

public struct NettopParser: Sendable {
    private var pending = Data()
    private var capturedAt: Date?
    private var columns: (received: Int, sent: Int)?
    private var processes: [ProcessTraffic] = []

    public init() {}

    public mutating func append(_ data: Data, at date: Date) -> [ProcessTrafficSnapshot] {
        pending.append(data)
        var result: [ProcessTrafficSnapshot] = []
        var lineStart = pending.startIndex
        let end = pending.endIndex
        while let newline = pending[lineStart..<end].firstIndex(of: 10) {
            let lineSlice = trimASCIIWhitespace(pending[lineStart..<newline])
            lineStart = pending.index(after: newline)
            guard !lineSlice.isEmpty else { continue }
            if lineSlice.contains(UInt8(ascii: "\"")) {
                parseQuotedLine(String(decoding: lineSlice, as: UTF8.self), at: date, into: &result)
            } else {
                parseFastLine(lineSlice, at: date, into: &result)
            }
        }
        if lineStart == end {
            pending.removeAll(keepingCapacity: true)
        } else if lineStart > pending.startIndex {
            pending.removeSubrange(pending.startIndex..<lineStart)
        }
        return result
    }

    private mutating func parseFastLine(_ line: Data.SubSequence, at date: Date, into result: inout [ProcessTrafficSnapshot]) {
        // Check header line: starts with comma (empty first field)
        if line.first == UInt8(ascii: ",") {
            var fieldIndex = 0
            var fieldStart = line.startIndex
            var receivedIndex: Int?
            var sentIndex: Int?
            var cursor = line.startIndex
            while true {
                let atEnd = cursor == line.endIndex
                if atEnd || line[cursor] == UInt8(ascii: ",") {
                    let slice = line[fieldStart..<cursor]
                    if slice.elementsEqual("bytes_in".utf8) { receivedIndex = fieldIndex }
                    else if slice.elementsEqual("bytes_out".utf8) { sentIndex = fieldIndex }
                    if atEnd { break }
                    fieldIndex += 1
                    fieldStart = line.index(after: cursor)
                }
                cursor = line.index(after: cursor)
            }
            if let received = receivedIndex, let sent = sentIndex {
                if let capturedAt {
                    result.append(ProcessTrafficSnapshot(capturedAt: capturedAt, processes: processes))
                }
                capturedAt = date
                columns = (received, sent)
                processes = []
            }
            return
        }

        guard let columns else { return }
        let needed = max(columns.received, columns.sent)
        var fieldIndex = 0
        var fieldStart = line.startIndex
        var processSlice: Data.SubSequence?
        var receivedSlice: Data.SubSequence?
        var sentSlice: Data.SubSequence?
        var cursor = line.startIndex
        while true {
            let atEnd = cursor == line.endIndex
            if atEnd || line[cursor] == UInt8(ascii: ",") {
                if fieldIndex == 0 { processSlice = line[fieldStart..<cursor] }
                if fieldIndex == columns.received { receivedSlice = line[fieldStart..<cursor] }
                if fieldIndex == columns.sent { sentSlice = line[fieldStart..<cursor] }
                if atEnd || fieldIndex >= needed { break }
                fieldIndex += 1
                fieldStart = line.index(after: cursor)
            }
            cursor = line.index(after: cursor)
        }

        guard let process = processSlice,
              let receivedBytes = receivedSlice.flatMap(parseUInt64),
              let sentBytes = sentSlice.flatMap(parseUInt64),
              let separator = process.lastIndex(of: UInt8(ascii: ".")),
              let pid = parsePositiveInt32(process[process.index(after: separator)...]) else { return }
        processes.append(ProcessTraffic(
            pid: pid,
            name: String(decoding: process[..<separator], as: UTF8.self),
            traffic: Traffic(received: receivedBytes, sent: sentBytes)
        ))
    }

    private mutating func parseQuotedLine(_ line: String, at date: Date, into result: inout [ProcessTrafficSnapshot]) {
        let fields = csvFields(line)
        if fields.first == "", let received = fields.firstIndex(of: "bytes_in"), let sent = fields.firstIndex(of: "bytes_out") {
            if let capturedAt {
                result.append(ProcessTrafficSnapshot(capturedAt: capturedAt, processes: processes))
            }
            capturedAt = date
            columns = (received, sent)
            processes = []
            return
        }
        guard let columns, fields.count > max(columns.received, columns.sent),
              let process = fields.first, let separator = process.lastIndex(of: "."),
              let pid = Int32(process[process.index(after: separator)...]), pid > 0,
              let received = UInt64(fields[columns.received]), let sent = UInt64(fields[columns.sent]) else { return }
        processes.append(ProcessTraffic(pid: pid, name: String(process[..<separator]),
                                        traffic: Traffic(received: received, sent: sent)))
    }

    private func trimASCIIWhitespace(_ slice: Data.SubSequence) -> Data.SubSequence {
        var start = slice.startIndex
        var end = slice.endIndex
        while start < end, isASCIIWhitespace(slice[start]) { start = slice.index(after: start) }
        while end > start, isASCIIWhitespace(slice[slice.index(before: end)]) { end = slice.index(before: end) }
        return slice[start..<end]
    }

    private func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 32 || byte == 9 || byte == 13 || byte == 10
    }

    private func parseUInt64(_ slice: Data.SubSequence) -> UInt64? {
        guard !slice.isEmpty else { return nil }
        var value: UInt64 = 0
        for byte in slice {
            guard byte >= 48, byte <= 57 else { return nil }
            let digit = UInt64(byte - 48)
            let (mul, overflow1) = value.multipliedReportingOverflow(by: 10)
            let (sum, overflow2) = mul.addingReportingOverflow(digit)
            guard !overflow1, !overflow2 else { return nil }
            value = sum
        }
        return value
    }

    private func parsePositiveInt32(_ slice: Data.SubSequence) -> Int32? {
        guard let value = parseUInt64(slice), value > 0, value <= UInt64(Int32.max) else { return nil }
        return Int32(value)
    }

    private func csvFields(_ line: String) -> [String] {
        var fields = [String]()
        var field = ""
        var quoted = false
        var iterator = line.makeIterator()
        while let character = iterator.next() {
            if character == "\"" { quoted.toggle() }
            else if character == ",", !quoted { fields.append(field); field = "" }
            else { field.append(character) }
        }
        fields.append(field)
        return fields
    }
}
