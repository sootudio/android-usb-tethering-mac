import Foundation

struct Lease {
    var address: [UInt8]
    var mask: [UInt8]
    var router: [UInt8]
    var dns: [[UInt8]]
    var server: [UInt8]
    var seconds: UInt32

    var prefixLength: Int { mask.reduce(0) { $0 + $1.nonzeroBitCount } }
    var subnet: [UInt8] { zip(address, mask).map { $0 & $1 } }

    /// Checks that what the phone handed out is plausible for tethering. Returns the reason if not.
    var problem: String? {
        guard address.count == 4, mask.count == 4, router.count == 4 else { return "The address from the phone is malformed." }
        let isPrivate = address[0] == 10
            || (address[0] == 172 && (16...31).contains(address[1]))
            || (address[0] == 192 && address[1] == 168)
        guard isPrivate else { return "The address from the phone (\(address.dotted)) is not in a private range." }

        let maskValue = mask.be32(0)
        let inverted = ~maskValue
        guard inverted & (inverted &+ 1) == 0, (16...30).contains(prefixLength) else {
            return "The subnet mask from the phone (\(mask.dotted)) is not acceptable."
        }

        let addressValue = address.be32(0)
        let routerValue = router.be32(0)
        guard routerValue & maskValue == addressValue & maskValue, routerValue != addressValue else {
            return "The gateway from the phone (\(router.dotted)) is not on the same subnet."
        }
        for host in [addressValue, routerValue] {
            let hostPart = host & inverted
            guard hostPart != 0, hostPart != inverted else { return "The address from the phone is a network or broadcast address." }
        }
        return nil
    }
}

/// The tunnel carries bare IP packets, so Ethernet framing, ARP and DHCP are handled here.
final class Shim {
    private let mac: [UInt8]
    private let sendFrame: ([UInt8]) -> Void
    private let lock = NSLock()
    private var gatewayMAC: [UInt8]?
    private var lease: Lease?
    private var xid = UInt32.random(in: 1...UInt32.max)
    private var requested = false
    private var rejections = 0
    private var tunnelSink: (([UInt8]) -> Void)?

    var onLease: ((Lease) -> Void)?
    var onFatal: ((String) -> Void)?

    private static let broadcastMAC = [UInt8](repeating: 0xff, count: 6)
    private static let broadcastIP: [UInt8] = [255, 255, 255, 255]
    private static let maxRejections = 5

    init(mac: [UInt8], sendFrame: @escaping ([UInt8]) -> Void) {
        self.mac = mac
        self.sendFrame = sendFrame
    }

    var currentLease: Lease? {
        lock.lock()
        defer { lock.unlock() }
        return lease
    }

    func setTunnelSink(_ sink: @escaping ([UInt8]) -> Void) {
        lock.lock()
        tunnelSink = sink
        lock.unlock()
    }

    // MARK: Mac to phone

    func wrap(ipPacket: ArraySlice<UInt8>) -> [UInt8]? {
        lock.lock()
        let gateway = gatewayMAC
        lock.unlock()
        guard let gateway else { return nil }
        var frame = [UInt8](repeating: 0, count: 14)
        frame.put(0, gateway)
        frame.put(6, mac)
        frame.putBE16(12, 0x0800)
        frame.append(contentsOf: ipPacket)
        return frame
    }

    // MARK: Phone to Mac

    func receive(_ frame: [UInt8]) {
        guard frame.count >= 14 else { return }
        switch frame.be16(12) {
        case 0x0800: receiveIPv4(frame)
        case 0x0806: receiveARP(frame)
        default: break
        }
    }

    private func receiveIPv4(_ frame: [UInt8]) {
        guard frame.count >= 34, frame[14] >> 4 == 4 else { return }
        let headerLength = Int(frame[14] & 0x0f) * 4
        let totalLength = Int(frame.be16(16))
        guard headerLength >= 20, totalLength >= headerLength, frame.count >= 14 + totalLength else { return }
        let udpStart = 14 + headerLength
        if frame[23] == 17, totalLength >= headerLength + 8,
           frame.be16(udpStart) == 67, frame.be16(udpStart + 2) == 68 {
            receiveDHCP(Array(frame[0..<(14 + totalLength)]), bootp: udpStart + 8)
            return
        }
        lock.lock()
        let address = lease?.address
        let sink = tunnelSink
        lock.unlock()
        guard let address, let sink else { return }
        let source = Array(frame[26..<30])
        let destination = Array(frame[30..<34])
        guard destination == address || destination == Shim.broadcastIP else { return }
        guard source[0] != 127, source != address else { return }
        sink(Array(frame[14..<(14 + totalLength)]))
    }

    private func receiveARP(_ frame: [UInt8]) {
        guard frame.count >= 42, frame.be16(20) == 1 else { return }
        lock.lock()
        let address = lease?.address
        lock.unlock()
        guard let address, Array(frame[38..<42]) == address else { return }
        var reply = [UInt8](repeating: 0, count: 42)
        reply.put(0, Array(frame[6..<12]))
        reply.put(6, mac)
        reply.putBE16(12, 0x0806)
        reply.putBE16(14, 1)
        reply.putBE16(16, 0x0800)
        reply[18] = 6
        reply[19] = 4
        reply.putBE16(20, 2)
        reply.put(22, mac)
        reply.put(28, address)
        reply.put(32, Array(frame[22..<28]))
        reply.put(38, Array(frame[28..<32]))
        sendFrame(reply)
    }

    // MARK: DHCP

    func discover() {
        lock.lock()
        requested = false
        let id = xid
        lock.unlock()
        sendFrame(dhcpFrame(type: 1, xid: id, clientAddress: nil, requestedAddress: nil, server: nil))
    }

    func renew() {
        lock.lock()
        let current = lease
        requested = true
        let id = xid
        lock.unlock()
        guard let current else { return }
        debug("DHCP renew")
        sendFrame(dhcpFrame(type: 3, xid: id, clientAddress: current.address, requestedAddress: nil, server: nil))
    }

    private func receiveDHCP(_ frame: [UInt8], bootp: Int) {
        lock.lock()
        let id = xid
        lock.unlock()
        guard frame.count >= bootp + 240, frame[bootp] == 2, frame.be32(bootp + 4) == id else { return }
        guard Array(frame[(bootp + 236)..<(bootp + 240)]) == [0x63, 0x82, 0x53, 0x63] else { return }
        let offered = Array(frame[(bootp + 16)..<(bootp + 20)])

        var type: UInt8 = 0
        var mask: [UInt8] = [255, 255, 255, 0]
        var router: [UInt8]?
        var dns: [[UInt8]] = []
        var server: [UInt8]?
        var seconds: UInt32 = 3600
        var position = bootp + 240
        while position < frame.count {
            let tag = frame[position]
            if tag == 255 { break }
            if tag == 0 {
                position += 1
                continue
            }
            guard position + 1 < frame.count else { break }
            let length = Int(frame[position + 1])
            let start = position + 2
            guard start + length <= frame.count else { break }
            let value = Array(frame[start..<(start + length)])
            switch tag {
            case 53 where length >= 1: type = value[0]
            case 1 where length == 4: mask = value
            case 3 where length >= 4: router = Array(value[0..<4])
            case 6:
                var i = 0
                while i + 4 <= length, dns.count < 4 {
                    dns.append(Array(value[i..<(i + 4)]))
                    i += 4
                }
            case 54 where length == 4: server = value
            case 51 where length == 4: seconds = value.be32(0)
            default: break
            }
            position = start + length
        }

        let source = Array(frame[26..<30])
        switch type {
        case 2:
            lock.lock()
            let alreadyRequested = requested
            requested = true
            lock.unlock()
            guard !alreadyRequested else { return }
            debug("DHCP offer \(offered.dotted) (server \((server ?? source).dotted))")
            sendFrame(dhcpFrame(type: 3, xid: id, clientAddress: nil, requestedAddress: offered, server: server ?? source))
        case 5:
            let gateway = router ?? server ?? source
            let granted = Lease(address: offered, mask: mask, router: gateway,
                                dns: dns.isEmpty ? [gateway] : dns, server: server ?? source, seconds: seconds)
            lock.lock()
            let wasRequested = requested
            let previous = lease
            lock.unlock()
            guard wasRequested else { return }
            if let problem = granted.problem {
                onFatal?(problem)
                return
            }
            if let previous, previous.address != granted.address || previous.router != granted.router {
                onFatal?("The phone changed the address. Connect again.")
                return
            }
            lock.lock()
            lease = granted
            gatewayMAC = Array(frame[6..<12])
            rejections = 0
            lock.unlock()
            if previous == nil { onLease?(granted) } else { debug("DHCP lease renewed (\(seconds)s)") }
        case 6:
            lock.lock()
            rejections += 1
            let count = rejections
            let hadLease = lease != nil
            xid = UInt32.random(in: 1...UInt32.max)
            lock.unlock()
            if hadLease || count > Shim.maxRejections {
                onFatal?("The phone refused the address request. Turn USB tethering off and on, then connect again.")
                return
            }
            log("The phone refused the address request; retrying (\(count)/\(Shim.maxRejections)).")
            discover()
        default:
            break
        }
    }

    private func dhcpFrame(type: UInt8, xid: UInt32, clientAddress: [UInt8]?, requestedAddress: [UInt8]?, server: [UInt8]?) -> [UInt8] {
        var options: [UInt8] = [53, 1, type]
        if let requestedAddress { options += [50, 4] + requestedAddress }
        if let server { options += [54, 4] + server }
        options += [55, 4, 1, 3, 6, 51]
        options.append(255)

        var bootp = [UInt8](repeating: 0, count: 240)
        bootp[0] = 1
        bootp[1] = 1
        bootp[2] = 6
        bootp.putBE32(4, xid)
        bootp.putBE16(10, 0x8000)
        if let clientAddress { bootp.put(12, clientAddress) }
        bootp.put(28, mac)
        bootp.put(236, [0x63, 0x82, 0x53, 0x63])
        bootp += options
        if bootp.count < 300 { bootp += [UInt8](repeating: 0, count: 300 - bootp.count) }

        let udpLength = 8 + bootp.count
        let ipLength = 20 + udpLength
        var frame = [UInt8](repeating: 0, count: 14 + 20 + 8)
        frame.put(0, Shim.broadcastMAC)
        frame.put(6, mac)
        frame.putBE16(12, 0x0800)
        frame[14] = 0x45
        frame.putBE16(16, UInt16(ipLength))
        frame[22] = 64
        frame[23] = 17
        frame.put(26, clientAddress ?? [0, 0, 0, 0])
        frame.put(30, Shim.broadcastIP)
        frame.putBE16(24, internetChecksum(frame[14..<34]))
        frame.putBE16(34, 68)
        frame.putBE16(36, 67)
        frame.putBE16(38, UInt16(udpLength))
        return frame + bootp
    }
}
