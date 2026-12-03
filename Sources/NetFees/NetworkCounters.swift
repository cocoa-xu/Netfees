import Darwin
import Foundation
import NetFeesCore

enum NetworkCounters {
    private static let bufferLock = NSLock()
    private nonisolated(unsafe) static var scratchBuffer = Data()

    static func read() throws -> [String: InterfaceCounter] {
        bufferLock.lock()
        defer { bufferLock.unlock() }
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        for _ in 0..<3 {
            var size = 0
            guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if scratchBuffer.count < size {
                scratchBuffer.count = size
            }
            let status = scratchBuffer.withUnsafeMutableBytes {
                sysctl(&mib, UInt32(mib.count), $0.baseAddress, &size, nil, 0)
            }
            if status != 0 {
                if errno == ENOMEM { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return scratchBuffer.withUnsafeBytes { bytes in
                var result: [String: InterfaceCounter] = [:]
                var offset = 0
                let headerSize = MemoryLayout<if_msghdr2>.size
                let sdlMinSize = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data) ?? 8
                while offset + 4 <= size {
                    let length = Int(bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
                    guard length >= 4, offset + length <= size else { break }
                    let type = bytes[offset + 3]
                    if type == RTM_IFINFO2, length >= headerSize {
                        let message = bytes.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                        if message.ifm_flags & IFF_LOOPBACK == 0 {
                            if let name = physicalInterfaceName(bytes: bytes, messageOffset: offset, messageLength: length,
                                                                headerSize: headerSize, sdlMinSize: sdlMinSize, message: message) {
                                result[name] = InterfaceCounter(index: message.ifm_index,
                                    received: message.ifm_data.ifi_ibytes,
                                    sent: message.ifm_data.ifi_obytes)
                            }
                        }
                    }
                    offset += length
                }
                return result
            }
        }
        throw POSIXError(.ENOMEM)
    }

    // Count the physical path once, including VPN transport on en*.
    // Reads the embedded sockaddr_dl directly to avoid per-interface if_indextoname/getifaddrs syscalls.
    private static func physicalInterfaceName(bytes: UnsafeRawBufferPointer, messageOffset: Int, messageLength: Int,
                                              headerSize: Int, sdlMinSize: Int, message: if_msghdr2) -> String? {
        if (message.ifm_addrs & RTA_IFP) != 0, (message.ifm_addrs & (RTA_IFP - 1)) == 0 {
            let sdlOffset = messageOffset + headerSize
            if sdlOffset + sdlMinSize <= messageOffset + messageLength {
                let family = bytes[sdlOffset + 1]
                let nlen = Int(bytes[sdlOffset + 5])
                let nameStart = sdlOffset + sdlMinSize
                if family == UInt8(AF_LINK), nlen > 0, nameStart + nlen <= messageOffset + messageLength {
                    guard isPhysicalEnName(bytes: bytes, start: nameStart, length: nlen) else { return nil }
                    return String(decoding: bytes[nameStart..<(nameStart + nlen)], as: UTF8.self)
                }
            }
        }
        var nameBuffer = [CChar](repeating: 0, count: Int(IFNAMSIZ))
        guard if_indextoname(UInt32(message.ifm_index), &nameBuffer) != nil else { return nil }
        let name = String(decoding: nameBuffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        guard name.hasPrefix("en"), name.count >= 3, name.dropFirst(2).allSatisfy(\.isNumber) else { return nil }
        return name
    }

    private static func isPhysicalEnName(bytes: UnsafeRawBufferPointer, start: Int, length: Int) -> Bool {
        guard length >= 3,
              bytes[start] == UInt8(ascii: "e"),
              bytes[start + 1] == UInt8(ascii: "n") else { return false }
        for index in (start + 2)..<(start + length) {
            let byte = bytes[index]
            if byte < UInt8(ascii: "0") || byte > UInt8(ascii: "9") { return false }
        }
        return true
    }
}
