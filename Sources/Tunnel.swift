import Foundation
import SystemConfiguration

/// One utun interface plus the address and network service published on top of it.
final class Tunnel {
    let name: String
    private let fd: Int32
    private var store: SCDynamicStore?
    private var storeKeys: [String] = []
    private let lock = NSLock()
    private var closed = false

    private static let serviceID = "tetherbar"
    private static let utunControl = "com.apple.net.utun_control"
    private static let ctliocginfo: UInt = 0xc064_4e03
    private static let utunOptIfname: Int32 = 2

    init() throws {
        let socketFD = socket(PF_SYSTEM, SOCK_DGRAM, SYSPROTO_CONTROL)
        guard socketFD >= 0 else { throw TetherError("Could not create the tunnel socket: \(String(cString: strerror(errno)))") }

        var info = ctl_info()
        withUnsafeMutableBytes(of: &info.ctl_name) { buffer in
            let bytes = Array(Tunnel.utunControl.utf8)
            for (i, b) in bytes.enumerated() where i < buffer.count - 1 { buffer[i] = b }
        }
        guard ioctl(socketFD, Tunnel.ctliocginfo, &info) == 0 else {
            Darwin.close(socketFD)
            throw TetherError("Could not look up the utun control: \(String(cString: strerror(errno)))")
        }

        var address = sockaddr_ctl()
        address.sc_len = UInt8(MemoryLayout<sockaddr_ctl>.size)
        address.sc_family = UInt8(AF_SYSTEM)
        address.ss_sysaddr = UInt16(AF_SYS_CONTROL)
        address.sc_id = info.ctl_id
        address.sc_unit = 0
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(socketFD, $0, socklen_t(MemoryLayout<sockaddr_ctl>.size))
            }
        }
        guard connected == 0 else {
            Darwin.close(socketFD)
            throw TetherError("Could not open utun (needs root): \(String(cString: strerror(errno)))")
        }

        var nameBuffer = [CChar](repeating: 0, count: Int(IFNAMSIZ))
        var nameLength = socklen_t(nameBuffer.count)
        guard getsockopt(socketFD, SYSPROTO_CONTROL, Tunnel.utunOptIfname, &nameBuffer, &nameLength) == 0 else {
            Darwin.close(socketFD)
            throw TetherError("Could not read the utun interface name.")
        }
        fd = socketFD
        name = String(cString: nameBuffer)
    }

    // MARK: Packets

    /// Returns the IP packet without the 4-byte address family header, or nil once closed.
    func read(into buffer: inout [UInt8]) -> ArraySlice<UInt8>? {
        let count = Darwin.read(fd, &buffer, buffer.count)
        guard count > 0 else { return nil }
        guard count > 4 else { return buffer[0..<0] }
        return buffer[4..<count]
    }

    func write(ipPacket: [UInt8]) {
        var out: [UInt8] = [0, 0, 0, UInt8(AF_INET)]
        out += ipPacket
        _ = Darwin.write(fd, out, out.count)
    }

    // MARK: Configuration

    /// Existing routes are never touched. The address is a point-to-point link to the phone;
    /// the default route is left to the system's service ranking.
    func configure(lease: Lease, mtu: Int) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        if let other = Tunnel.overlappingInterface(lease) {
            throw TetherError("The phone's subnet (\(lease.subnet.dotted)/\(lease.prefixLength)) overlaps the one on \(other). Disconnect that network and try again.")
        }
        let address = lease.address.dotted
        let router = lease.router.dotted
        try run("/sbin/ifconfig", [name, "inet", address, router, "netmask", "255.255.255.255", "mtu", String(mtu), "up"])
        try publishService(lease: lease)
    }

    /// Returns the name of an interface whose subnet overlaps the lease, if any.
    private static func overlappingInterface(_ lease: Lease) -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        let leaseAddress = lease.address.be32(0)
        let leaseMask = lease.mask.be32(0)
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let addressPointer = entry.pointee.ifa_addr, addressPointer.pointee.sa_family == UInt8(AF_INET),
                  let maskPointer = entry.pointee.ifa_netmask else { continue }
            if entry.pointee.ifa_flags & UInt32(IFF_LOOPBACK) != 0 { continue }
            let address = addressPointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            let mask = maskPointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            let common = mask & leaseMask
            if address & common == leaseAddress & common {
                return String(cString: entry.pointee.ifa_name)
            }
        }
        return nil
    }

    /// Publishes the tunnel as a network service. The system then assigns the default route
    /// and DNS by its own ranking.
    private func publishService(lease: Lease) throws {
        guard let store = SCDynamicStoreCreate(nil, Tunnel.serviceID as CFString, nil, nil) else {
            throw TetherError("Could not open the system configuration store.")
        }
        self.store = store

        let ipv4: [String: Any] = [
            "Addresses": [lease.address.dotted],
            "SubnetMasks": ["255.255.255.255"],
            "Router": lease.router.dotted,
            "InterfaceName": name,
        ]
        try set("State:/Network/Service/\(Tunnel.serviceID)/IPv4", ipv4)

        let dns: [String: Any] = ["ServerAddresses": lease.dns.map { $0.dotted }]
        try set("State:/Network/Service/\(Tunnel.serviceID)/DNS", dns)
    }

    private func set(_ key: String, _ value: [String: Any]) throws {
        guard let store else { return }
        SCDynamicStoreRemoveValue(store, key as CFString)
        // Temporary values are removed by the system when this process exits.
        guard SCDynamicStoreAddTemporaryValue(store, key as CFString, value as CFDictionary) else {
            throw TetherError("Could not publish the network service: \(key)")
        }
        storeKeys.append(key)
    }

    func teardown() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        if let store {
            for key in storeKeys { SCDynamicStoreRemoveValue(store, key as CFString) }
        }
        storeKeys.removeAll()
        Darwin.close(fd)
    }

    @discardableResult
    private func run(_ program: String, _ arguments: [String]) throws -> String {
        debug("\(program) \(arguments.joined(separator: " "))")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw TetherError("\(program) \(arguments.joined(separator: " ")) failed: \(output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return output
    }
}
