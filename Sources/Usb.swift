import Foundation
import IOKit
import IOUSBHost

/// Claims the phone's RNDIS control and data interfaces; does control requests and bulk I/O.
final class UsbLink {
    let productName: String
    private let control: IOUSBHostInterface
    private let data: IOUSBHostInterface
    private let controlNumber: UInt16
    private let bulkIn: IOUSBHostPipe
    private let bulkOut: IOUSBHostPipe
    private let outMaxPacket: Int
    private let writeLock = NSLock()
    private let readBuffer: NSMutableData

    static let readSize = 32768

    static func open() throws -> UsbLink {
        guard let (controlService, dataService, name) = findServices() else {
            throw TetherError("No RNDIS device found. Plug in the phone and turn on USB tethering.")
        }
        defer {
            IOObjectRelease(controlService)
            IOObjectRelease(dataService)
        }
        return try UsbLink(controlService: controlService, dataService: dataService, name: name)
    }

    private init(controlService: io_service_t, dataService: io_service_t, name: String) throws {
        productName = name
        controlNumber = UInt16(UsbLink.number(controlService, "bInterfaceNumber") ?? 0)
        let dataNumber = UsbLink.number(dataService, "bInterfaceNumber") ?? 1

        do {
            control = try IOUSBHostInterface(__ioService: controlService, options: [], queue: nil, interestHandler: nil)
            data = try IOUSBHostInterface(__ioService: dataService, options: [], queue: nil, interestHandler: nil)
        } catch {
            throw TetherError("Could not open the USB interface: \(error.localizedDescription)")
        }

        guard let endpoints = UsbLink.bulkEndpoints(of: data, interfaceNumber: dataNumber) else {
            throw TetherError("No bulk endpoints on the data interface.")
        }
        if endpoints.alternate != 0 {
            try data.selectAlternateSetting(endpoints.alternate)
        }
        bulkIn = try data.copyPipe(withAddress: endpoints.inAddress)
        bulkOut = try data.copyPipe(withAddress: endpoints.outAddress)
        outMaxPacket = endpoints.outMaxPacket
        readBuffer = NSMutableData(length: UsbLink.readSize)!
        debug("control interface \(controlNumber), data interface \(dataNumber), IN 0x\(String(endpoints.inAddress, radix: 16)) OUT 0x\(String(endpoints.outAddress, radix: 16))")
    }

    func close() {
        try? bulkIn.__abort(with: .synchronous)
        try? bulkOut.__abort(with: .synchronous)
        data.destroy()
        control.destroy()
    }

    // MARK: Control channel

    func sendEncapsulated(_ message: [UInt8]) throws {
        let request = IOUSBDeviceRequest(bmRequestType: 0x21, bRequest: 0x00, wValue: 0,
                                         wIndex: controlNumber, wLength: UInt16(message.count))
        let payload = NSMutableData(bytes: message, length: message.count)
        var transferred = 0
        try control.__send(request, data: payload, bytesTransferred: &transferred, completionTimeout: 2)
    }

    func getEncapsulated() -> [UInt8]? {
        let size = 1024
        let request = IOUSBDeviceRequest(bmRequestType: 0xA1, bRequest: 0x01, wValue: 0,
                                         wIndex: controlNumber, wLength: UInt16(size))
        guard let payload = NSMutableData(length: size) else { return nil }
        var transferred = 0
        do {
            try control.__send(request, data: payload, bytesTransferred: &transferred, completionTimeout: 2)
        } catch {
            return nil
        }
        guard transferred > 0 else { return nil }
        return [UInt8](UnsafeRawBufferPointer(start: payload.bytes, count: transferred))
    }

    // MARK: Data channel

    func read() throws -> [UInt8] {
        var transferred = 0
        try bulkIn.__sendIORequest(with: readBuffer, bytesTransferred: &transferred, completionTimeout: 0)
        return [UInt8](UnsafeRawBufferPointer(start: readBuffer.bytes, count: transferred))
    }

    func write(_ bytes: [UInt8]) throws {
        var out = bytes
        // A transfer that is an exact multiple of the endpoint packet size has no
        // short packet to end it, so pad it by one byte.
        if out.count % outMaxPacket == 0 { out.append(0) }
        let payload = NSMutableData(bytes: out, length: out.count)
        var transferred = 0
        writeLock.lock()
        defer { writeLock.unlock() }
        try bulkOut.__sendIORequest(with: payload, bytesTransferred: &transferred, completionTimeout: 5)
    }

    // MARK: Discovery

    private static func number(_ service: io_service_t, _ key: String) -> Int? {
        let value = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        return (value as? NSNumber)?.intValue
    }

    private static func string(_ service: io_service_t, _ key: String) -> String? {
        let value = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        return value as? String
    }

    /// Strips control characters and newlines from the device-supplied name and caps its length.
    private static func cleanName(_ raw: String?) -> String {
        let scalars = (raw ?? "").unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) }
        let cleaned = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? "USB device" : String(cleaned.prefix(48))
    }

    private static func isRndisControl(_ service: io_service_t) -> Bool {
        let cls = number(service, "bInterfaceClass")
        let sub = number(service, "bInterfaceSubClass")
        let proto = number(service, "bInterfaceProtocol")
        // 0xE0/01/03 = wireless controller RNDIS, 0xEF/04/01 = miscellaneous RNDIS
        return (cls == 0xE0 && sub == 0x01 && proto == 0x03) || (cls == 0xEF && sub == 0x04 && proto == 0x01)
    }

    /// Finds an RNDIS control interface and the CDC Data (0x0A) interface next to it on the same device.
    private static func findServices() -> (io_service_t, io_service_t, String)? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostInterface"), &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        while true {
            let service = IOIteratorNext(iterator)
            if service == 0 { return nil }
            guard isRndisControl(service) else {
                IOObjectRelease(service)
                continue
            }
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(service, kIOServicePlane, &parent) == KERN_SUCCESS else {
                IOObjectRelease(service)
                continue
            }
            defer { IOObjectRelease(parent) }
            let name = cleanName(string(parent, "USB Product Name"))
            let controlNumber = number(service, "bInterfaceNumber") ?? 0

            var children: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(parent, kIOServicePlane, &children) == KERN_SUCCESS else {
                IOObjectRelease(service)
                continue
            }
            defer { IOObjectRelease(children) }
            while true {
                let child = IOIteratorNext(children)
                if child == 0 { break }
                if number(child, "bInterfaceClass") == 0x0A, number(child, "bInterfaceNumber") == controlNumber + 1 {
                    return (service, child, name)
                }
                IOObjectRelease(child)
            }
            IOObjectRelease(service)
        }
    }

    private struct Endpoints {
        var alternate = 0
        var inAddress = 0
        var outAddress = 0
        var outMaxPacket = 512
    }

    /// Walks the configuration descriptor for the data interface's bulk IN and OUT endpoints.
    private static func bulkEndpoints(of interface: IOUSBHostInterface, interfaceNumber: Int) -> Endpoints? {
        let config = interface.configurationDescriptor
        let total = Int(config.pointee.wTotalLength)
        let raw = UnsafeRawPointer(config)
        var offset = 0
        var currentInterface = -1
        var current = Endpoints()
        var foundIn = false
        var foundOut = false

        while offset + 2 <= total {
            let length = Int(raw.load(fromByteOffset: offset, as: UInt8.self))
            let type = raw.load(fromByteOffset: offset + 1, as: UInt8.self)
            if length < 2 || offset + length > total { break }
            if type == 4, length >= 9 {
                if foundIn && foundOut { return current }
                currentInterface = Int(raw.load(fromByteOffset: offset + 2, as: UInt8.self))
                current = Endpoints()
                current.alternate = Int(raw.load(fromByteOffset: offset + 3, as: UInt8.self))
                foundIn = false
                foundOut = false
            } else if type == 5, length >= 7, currentInterface == interfaceNumber {
                let address = Int(raw.load(fromByteOffset: offset + 2, as: UInt8.self))
                let attributes = raw.load(fromByteOffset: offset + 3, as: UInt8.self)
                let maxPacket = Int(raw.load(fromByteOffset: offset + 4, as: UInt8.self))
                    | Int(raw.load(fromByteOffset: offset + 5, as: UInt8.self)) << 8
                if attributes & 0x03 == 0x02 {
                    if address & 0x80 != 0 {
                        current.inAddress = address
                        foundIn = true
                    } else {
                        current.outAddress = address
                        current.outMaxPacket = max(maxPacket & 0x7ff, 1)
                        foundOut = true
                    }
                }
            }
            offset += length
        }
        return foundIn && foundOut ? current : nil
    }
}
