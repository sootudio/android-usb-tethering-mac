import Foundation

let usage = """
Usage: sudo tetherbar [options]

  Use an Android phone's USB tethering on a Mac. Turn on USB tethering on the
  phone first, then run this. Press Ctrl+C to stop.

Options:
  --probe             Test the USB link and DHCP only, then exit
                      (no root needed, network settings untouched)
  --mtu <value>       Tunnel MTU (default 1400)
  --verbose           Print progress details
  --owner-pid <pid>   Exit when this process goes away (used by the menu bar app)
  --stop-file <path>  Exit when this file disappears (used by the menu bar app)
  --status-log        Write progress to /var/run/tetherbar.log (used by the menu bar app)
  --help              Show this help
"""

var probeOnly = false
var mtu = 1400
var ownerPID: pid_t?
var stopFile: String?
var statusLog = false
let statusLogPath = "/var/run/tetherbar.log"
var arguments = Array(CommandLine.arguments.dropFirst())
while !arguments.isEmpty {
    let argument = arguments.removeFirst()
    switch argument {
    case "--probe": probeOnly = true
    case "--verbose": verbose = true
    case "--mtu":
        guard let value = arguments.first.flatMap({ Int($0) }), (576...1500).contains(value) else {
            log("--mtu must be a number between 576 and 1500.")
            exit(2)
        }
        mtu = value
        arguments.removeFirst()
    case "--owner-pid":
        guard let value = arguments.first.flatMap({ pid_t($0) }), value > 1 else {
            log("--owner-pid is not a valid process id.")
            exit(2)
        }
        ownerPID = value
        arguments.removeFirst()
    case "--stop-file":
        guard let value = arguments.first, !value.isEmpty else {
            log("--stop-file needs a path.")
            exit(2)
        }
        stopFile = value
        arguments.removeFirst()
    case "--status-log": statusLog = true
    case "--help", "-h":
        print(usage)
        exit(0)
    default:
        log("Unknown option: \(argument)\n\n\(usage)")
        exit(2)
    }
}

if !probeOnly && geteuid() != 0 {
    log("Changing network settings needs root. Run with sudo.")
    exit(1)
}

var hangupSource: DispatchSourceSignal?
var tunnel: Tunnel?
var usbLink: UsbLink?
let shutdownLock = NSLock()
var shuttingDown = false

func shutdown(_ message: String, code: Int32) -> Never {
    shutdownLock.lock()
    if shuttingDown {
        shutdownLock.unlock()
        while true { sleep(1) }
    }
    shuttingDown = true
    shutdownLock.unlock()
    log(message)
    tunnel?.teardown()
    usbLink?.close()
    exit(code)
}

if statusLog && !probeOnly {
    // Created fresh in a root-only directory; symlinks are not followed.
    let fd = open(statusLogPath, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o644)
    if fd >= 0 {
        fchmod(fd, 0o644)
        dup2(fd, STDERR_FILENO)
        close(fd)
    }
    // The menu bar app reads the "start", "Address", "Connected (" and "error:" lines.
    log("start \(getpid())")
}

var watchTimer: DispatchSourceTimer?
if ownerPID != nil || stopFile != nil {
    let timer = DispatchSource.makeTimerSource(queue: .global())
    timer.schedule(deadline: .now() + 1, repeating: 1)
    timer.setEventHandler {
        if let ownerPID, kill(ownerPID, 0) != 0, errno == ESRCH {
            shutdown("The app quit; disconnecting.", code: 0)
        }
        if let stopFile, access(stopFile, F_OK) != 0 {
            shutdown("Disconnected.", code: 0)
        }
    }
    timer.resume()
    watchTimer = timer
}

do {
    let usb = try UsbLink.open()
    usbLink = usb
    log("Device: \(usb.productName)")

    let session = try Rndis.handshake(usb)
    debug("RNDIS up, host MAC \(session.hostMAC.macString), max transfer \(session.maxTransferSize)")

    if ownerPID != nil {
        signal(SIGHUP, SIG_IGN)
    } else {
        signal(SIGHUP, SIG_IGN)
        let hangup = DispatchSource.makeSignalSource(signal: SIGHUP, queue: .global())
        hangup.setEventHandler { shutdown("Terminal closed; stopping.", code: 0) }
        hangup.resume()
        hangupSource = hangup
    }

    let shim = Shim(mac: session.hostMAC) { frame in
        do {
            try usb.write(Rndis.pack(frame))
        } catch {
            shutdown("error: sending to the phone failed (cable unplugged or tethering turned off): \(error.localizedDescription)", code: 1)
        }
    }

    let leased = DispatchSemaphore(value: 0)
    shim.onLease = { _ in leased.signal() }
    shim.onFatal = { message in shutdown("error: \(message)", code: 1) }

    Thread.detachNewThread {
        while true {
            autoreleasepool {
                do {
                    let chunk = try usb.read()
                    for frame in Rndis.unpack(chunk) { shim.receive(frame) }
                } catch {
                    shutdown("error: the phone disconnected: \(error.localizedDescription)", code: 1)
                }
            }
        }
    }

    var lease: Lease?
    for attempt in 1...5 {
        debug("DHCP discover, attempt \(attempt)")
        shim.discover()
        if leased.wait(timeout: .now() + 2) == .success {
            lease = shim.currentLease
            break
        }
    }
    guard let lease else { throw TetherError("The phone did not hand out an address. Turn USB tethering off and on, then try again.") }
    log("Address \(lease.address.dotted)/\(lease.prefixLength), gateway \(lease.router.dotted), DNS \(lease.dns.map { $0.dotted }.joined(separator: " "))")

    if probeOnly {
        shutdown("Probe OK: USB link and DHCP both work.", code: 0)
    }

    let tun = try Tunnel()
    tunnel = tun
    try tun.configure(lease: lease, mtu: mtu)
    shim.setTunnelSink { tun.write(ipPacket: $0) }

    Thread.detachNewThread {
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            autoreleasepool {
                guard let packet = tun.read(into: &buffer) else {
                    shutdown("error: the tunnel closed.", code: 1)
                }
                guard let first = packet.first, first >> 4 == 4 else { return }
                guard let frame = shim.wrap(ipPacket: packet) else { return }
                do {
                    try usb.write(Rndis.pack(frame))
                } catch {
                    shutdown("error: sending to the phone failed (cable unplugged or tethering turned off): \(error.localizedDescription)", code: 1)
                }
            }
        }
    }

    let renewInterval = max(Int(lease.seconds / 2), 60)
    let renewTimer = DispatchSource.makeTimerSource(queue: .global())
    renewTimer.schedule(deadline: .now() + .seconds(renewInterval), repeating: .seconds(renewInterval))
    renewTimer.setEventHandler { shim.renew() }
    renewTimer.resume()

    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    var signalSources: [DispatchSourceSignal] = []
    for number in [SIGINT, SIGTERM] {
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
        source.setEventHandler { shutdown("\nStopped. Network settings are back to normal.", code: 0) }
        source.resume()
        signalSources.append(source)
    }

    log("Connected (\(tun.name)). Wi-Fi takes priority while it is connected. Press Ctrl+C to stop.")
    dispatchMain()
} catch {
    shutdown("error: \(error)", code: 1)
}
