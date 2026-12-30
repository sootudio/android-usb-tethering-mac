import Foundation

struct TetherError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

extension Array where Element == UInt8 {
    func le32(_ o: Int) -> UInt32 {
        UInt32(self[o]) | UInt32(self[o + 1]) << 8 | UInt32(self[o + 2]) << 16 | UInt32(self[o + 3]) << 24
    }

    func be16(_ o: Int) -> UInt16 {
        UInt16(self[o]) << 8 | UInt16(self[o + 1])
    }

    func be32(_ o: Int) -> UInt32 {
        UInt32(self[o]) << 24 | UInt32(self[o + 1]) << 16 | UInt32(self[o + 2]) << 8 | UInt32(self[o + 3])
    }

    mutating func putLE32(_ o: Int, _ v: UInt32) {
        self[o] = UInt8(v & 0xff)
        self[o + 1] = UInt8((v >> 8) & 0xff)
        self[o + 2] = UInt8((v >> 16) & 0xff)
        self[o + 3] = UInt8((v >> 24) & 0xff)
    }

    mutating func putBE16(_ o: Int, _ v: UInt16) {
        self[o] = UInt8(v >> 8)
        self[o + 1] = UInt8(v & 0xff)
    }

    mutating func putBE32(_ o: Int, _ v: UInt32) {
        self[o] = UInt8((v >> 24) & 0xff)
        self[o + 1] = UInt8((v >> 16) & 0xff)
        self[o + 2] = UInt8((v >> 8) & 0xff)
        self[o + 3] = UInt8(v & 0xff)
    }

    mutating func put(_ o: Int, _ bytes: [UInt8]) {
        for (i, b) in bytes.enumerated() { self[o + i] = b }
    }

    var dotted: String { map { String($0) }.joined(separator: ".") }
    var macString: String { map { String(format: "%02x", $0) }.joined(separator: ":") }
}

func internetChecksum(_ bytes: ArraySlice<UInt8>) -> UInt16 {
    var sum: UInt32 = 0
    var i = bytes.startIndex
    while i + 1 < bytes.endIndex {
        sum += UInt32(bytes[i]) << 8 | UInt32(bytes[i + 1])
        i += 2
    }
    if i < bytes.endIndex { sum += UInt32(bytes[i]) << 8 }
    while sum > 0xffff { sum = (sum & 0xffff) + (sum >> 16) }
    return ~UInt16(sum)
}

var verbose = false

func log(_ message: String) {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
}

func debug(_ message: @autoclosure () -> String) {
    if verbose { log("  · " + message()) }
}
