import Foundation

/// RNDIS control handshake (initialize, query MAC, set packet filter) and data packet framing.
enum Rndis {
    static let msgPacket: UInt32 = 0x0000_0001
    static let msgInit: UInt32 = 0x0000_0002
    static let msgQuery: UInt32 = 0x0000_0004
    static let msgSet: UInt32 = 0x0000_0005
    static let completeBit: UInt32 = 0x8000_0000

    static let oidPermanentAddress: UInt32 = 0x0101_0101
    static let oidCurrentPacketFilter: UInt32 = 0x0001_010E
    // directed + all multicast + broadcast
    static let packetFilter: UInt32 = 0x01 | 0x04 | 0x08

    static let headerSize = 44

    struct Session {
        /// The MAC address the phone expects the host side to use.
        let hostMAC: [UInt8]
        let maxTransferSize: Int
    }

    static func handshake(_ usb: UsbLink) throws -> Session {
        var requestID: UInt32 = 0

        requestID += 1
        var initMsg = [UInt8](repeating: 0, count: 24)
        initMsg.putLE32(0, msgInit)
        initMsg.putLE32(4, 24)
        initMsg.putLE32(8, requestID)
        initMsg.putLE32(12, 1)
        initMsg.putLE32(16, 0)
        initMsg.putLE32(20, UInt32(UsbLink.readSize))
        let initDone = try command(usb, initMsg, requestID: requestID, name: "INITIALIZE")
        guard initDone.count >= 40 else { throw TetherError("RNDIS INITIALIZE reply is too short.") }
        let maxTransfer = Int(initDone.le32(36))

        requestID += 1
        var query = [UInt8](repeating: 0, count: 28)
        query.putLE32(0, msgQuery)
        query.putLE32(4, 28)
        query.putLE32(8, requestID)
        query.putLE32(12, oidPermanentAddress)
        query.putLE32(16, 0)
        query.putLE32(20, 20)
        let queryDone = try command(usb, query, requestID: requestID, name: "QUERY (MAC)")
        guard queryDone.count >= 24 else { throw TetherError("RNDIS QUERY reply is too short.") }
        let infoLength = Int(queryDone.le32(16))
        let infoOffset = Int(queryDone.le32(20)) + 8
        guard infoLength >= 6, infoOffset >= 24, infoOffset + 6 <= queryDone.count else {
            throw TetherError("RNDIS QUERY reply is malformed.")
        }
        let mac = Array(queryDone[infoOffset..<infoOffset + 6])

        requestID += 1
        var set = [UInt8](repeating: 0, count: 32)
        set.putLE32(0, msgSet)
        set.putLE32(4, 32)
        set.putLE32(8, requestID)
        set.putLE32(12, oidCurrentPacketFilter)
        set.putLE32(16, 4)
        set.putLE32(20, 20)
        set.putLE32(28, packetFilter)
        _ = try command(usb, set, requestID: requestID, name: "SET (packet filter)")

        return Session(hostMAC: mac, maxTransferSize: maxTransfer > 0 ? maxTransfer : UsbLink.readSize)
    }

    /// Sends a command and waits for the completion with the same request id. Status indications are skipped.
    private static func command(_ usb: UsbLink, _ message: [UInt8], requestID: UInt32, name: String) throws -> [UInt8] {
        let expected = message.le32(0) | completeBit
        do {
            try usb.sendEncapsulated(message)
        } catch {
            throw TetherError("RNDIS \(name) could not be sent: \(error.localizedDescription)")
        }
        for _ in 0..<100 {
            usleep(20_000)
            guard let reply = usb.getEncapsulated(), reply.count >= 16 else { continue }
            guard reply.le32(0) == expected, reply.le32(8) == requestID else { continue }
            let status = reply.le32(12)
            guard status == 0 else {
                throw TetherError("RNDIS \(name) was rejected: status 0x\(String(status, radix: 16))")
            }
            return reply
        }
        throw TetherError("RNDIS \(name) got no reply.")
    }

    static func pack(_ frame: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: headerSize + frame.count)
        out.putLE32(0, msgPacket)
        out.putLE32(4, UInt32(out.count))
        out.putLE32(8, 36)
        out.putLE32(12, UInt32(frame.count))
        out.put(headerSize, frame)
        return out
    }

    /// One USB transfer can carry several packets back to back.
    static func unpack(_ chunk: [UInt8]) -> [[UInt8]] {
        var frames: [[UInt8]] = []
        var offset = 0
        while offset + 16 <= chunk.count {
            let type = chunk.le32(offset)
            let length = Int(chunk.le32(offset + 4))
            if length < 16 || offset + length > chunk.count { break }
            if type == msgPacket {
                let dataOffset = Int(chunk.le32(offset + 8)) + 8
                let dataLength = Int(chunk.le32(offset + 12))
                if dataOffset >= 16, dataLength > 0, dataOffset + dataLength <= length {
                    frames.append(Array(chunk[(offset + dataOffset)..<(offset + dataOffset + dataLength)]))
                }
            }
            offset += length
        }
        return frames
    }
}
