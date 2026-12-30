import AppKit
import SystemConfiguration

/// English by default; Korean when it is the user's preferred language.
private let prefersKorean = Locale.preferredLanguages.first?.hasPrefix("ko") ?? false

private func L(_ english: String, _ korean: String) -> String {
    prefersKorean ? korean : english
}

enum LinkState {
    case idle
    case authorizing
    case connecting
    case connected(address: String, interface: String, since: Date)
    case disconnecting
    case failed(String)
}

final class Controller: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private let statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let detailLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let hintLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let toggleItem = NSMenuItem(title: "", action: #selector(toggle), keyEquivalent: "")

    private var state: LinkState = .idle
    private var helperPID: pid_t = 0
    private var timer: Timer?
    private var disconnectStarted: Date?

    private let workDirectory: URL
    private let stopURL: URL

    /// The helper lives in a root-owned location and writes its log to one,
    /// so neither can be changed without administrator rights.
    private static let helperPath = "/Library/PrivilegedHelperTools/tetherbar"
    private static let logPath = "/var/run/tetherbar.log"
    private static let serviceKey = "State:/Network/Service/tetherbar/IPv4"

    override init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        workDirectory = support.appendingPathComponent("TetherBar", isDirectory: true)
        stopURL = workDirectory.appendingPathComponent("running")
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusLine.isEnabled = false
        detailLine.isEnabled = false
        hintLine.isEnabled = false
        toggleItem.target = self

        menu.delegate = self
        menu.autoenablesItems = false
        menu.addItem(statusLine)
        menu.addItem(detailLine)
        menu.addItem(hintLine)
        menu.addItem(.separator())
        menu.addItem(toggleItem)
        menu.addItem(.separator())
        let logItem = NSMenuItem(title: L("Show Log", "기록 보기"), action: #selector(showLog), keyEquivalent: "")
        logItem.target = self
        menu.addItem(logItem)
        let quitItem = NSMenuItem(title: L("Quit TetherBar", "TetherBar 종료"), action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        statusItem.menu = menu

        let tick = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(tick, forMode: .common)
        timer = tick
        refresh()
    }

    func applicationWillTerminate(_ notification: Notification) {
        try? FileManager.default.removeItem(at: stopURL)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refresh()
    }

    // MARK: Actions

    @objc private func toggle() {
        switch state {
        case .idle, .failed: connect()
        case .connecting, .connected: disconnect()
        case .authorizing, .disconnecting: break
        }
    }

    private func connect() {
        guard helperIsTrusted() else {
            state = .failed(L("Helper not installed. Run “make install” in the repository.",
                              "도우미가 설치되지 않았습니다. 저장소에서 make install 을 실행하세요."))
            refresh()
            return
        }
        do {
            try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
            try Data().write(to: stopURL)
        } catch {
            state = .failed(L("Could not prepare the working folder.", "작업 폴더를 준비하지 못했습니다."))
            refresh()
            return
        }

        let shell = "\(shellQuote(Controller.helperPath)) --owner-pid \(getpid()) --stop-file \(shellQuote(stopURL.path))"
            + " --status-log > /dev/null 2>&1 < /dev/null & echo $!"
        let prompt = L("TetherBar wants to start USB tethering.", "TetherBar 가 USB 테더링을 연결하려고 합니다.")
        let script = "do shell script \"\(appleScriptEscape(shell))\""
            + " with prompt \"\(appleScriptEscape(prompt))\" with administrator privileges"

        state = .authorizing
        refresh()

        DispatchQueue.global().async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", script]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = Pipe()
            var launched = true
            do { try process.run() } catch { launched = false }
            var text = ""
            if launched {
                text = String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                process.waitUntilExit()
            }
            let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            DispatchQueue.main.async {
                if launched, process.terminationStatus == 0, pid > 1 {
                    self.helperPID = pid
                    self.state = .connecting
                } else {
                    // Cancelling the password prompt also lands here.
                    try? FileManager.default.removeItem(at: self.stopURL)
                    self.state = .idle
                }
                self.refresh()
            }
        }
    }

    private func disconnect() {
        try? FileManager.default.removeItem(at: stopURL)
        disconnectStarted = Date()
        state = .disconnecting
        refresh()
    }

    /// Only run the helper if it is a regular file owned by root that nobody else can write.
    private func helperIsTrusted() -> Bool {
        var info = stat()
        guard lstat(Controller.helperPath, &info) == 0 else { return false }
        let isRegular = info.st_mode & S_IFMT == S_IFREG
        let othersCanWrite = info.st_mode & (S_IWGRP | S_IWOTH) != 0
        return isRegular && info.st_uid == 0 && !othersCanWrite
    }

    @objc private func showLog() {
        if FileManager.default.fileExists(atPath: Controller.logPath) {
            NSWorkspace.shared.open(URL(fileURLWithPath: Controller.logPath))
        }
    }

    @objc private func quit() {
        try? FileManager.default.removeItem(at: stopURL)
        NSApp.terminate(nil)
    }

    // MARK: State tracking

    private func tick() {
        switch state {
        case .connecting, .connected, .disconnecting:
            let lines = logLines()
            if !helperAlive() {
                if case .disconnecting = state {
                    state = .idle
                } else {
                    let last = lines.last.map { String($0.prefix(140)) } ?? L("The connection ended.", "연결이 끊겼습니다.")
                    state = .failed(last.hasPrefix("error: ") ? String(last.dropFirst(7)) : last)
                }
                helperPID = 0
            } else if case .connecting = state, let connected = parseConnected(lines) {
                state = .connected(address: connected.address, interface: connected.interface, since: Date())
            }
        case .idle, .authorizing, .failed:
            break
        }
        refresh()
    }

    private func helperAlive() -> Bool {
        guard helperPID > 1 else { return false }
        // The helper runs as root, so signalling it is not permitted; only a missing pid gives ESRCH.
        return kill(helperPID, 0) == 0 || errno != ESRCH
    }

    /// Lines written by the helper this app started. Only the tail of the log is read.
    private func logLines() -> [String] {
        guard let handle = FileHandle(forReadingAtPath: Controller.logPath) else { return [] }
        defer { try? handle.close() }
        let limit: UInt64 = 64 * 1024
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > limit ? size - limit : 0)
        let data = (try? handle.readToEnd()) ?? Data()
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let start = lines.lastIndex(of: "start \(helperPID)") else { return [] }
        return Array(lines[(start + 1)...])
    }

    private func parseConnected(_ lines: [String]) -> (address: String, interface: String)? {
        guard let line = lines.last(where: { $0.hasPrefix("Connected (") }),
              let open = line.firstIndex(of: "("), let close = line.firstIndex(of: ")"), open < close else {
            return nil
        }
        let interface = String(line[line.index(after: open)..<close])
        var address = ""
        if let lease = lines.last(where: { $0.hasPrefix("Address ") }) {
            address = String(lease.dropFirst(8).prefix { $0 != "/" && $0 != "," })
        }
        return (address, interface)
    }

    private func primaryInterface() -> String? {
        guard let value = SCDynamicStoreCopyValue(nil, "State:/Network/Global/IPv4" as CFString) as? [String: Any] else {
            return nil
        }
        return value["PrimaryInterface"] as? String
    }

    /// A connection started outside this app (from the terminal), if one is published.
    private func externalTether() -> (address: String, interface: String)? {
        guard let value = SCDynamicStoreCopyValue(nil, Controller.serviceKey as CFString) as? [String: Any],
              let interface = value["InterfaceName"] as? String else {
            return nil
        }
        let address = (value["Addresses"] as? [String])?.first ?? ""
        return (address, interface)
    }

    // MARK: Display

    private func refresh() {
        var symbol = "iphone.slash"
        var detail: String?
        var hint: String?
        let otherNetworkHint = L("Another network (Wi-Fi) has priority. Turn it off to use the phone.",
                                 "Wi-Fi 등 다른 연결이 우선 중입니다. 끄면 폰 회선을 씁니다.")

        switch state {
        case .idle:
            if let external = externalTether() {
                statusLine.title = L("Connected (started from Terminal)", "연결됨 (터미널에서 실행 중)")
                detail = "\(external.address) (\(external.interface))"
                if let primary = primaryInterface(), primary != external.interface { hint = otherNetworkHint }
                toggleItem.title = L("Connect", "연결")
                toggleItem.isEnabled = false
                symbol = "iphone.radiowaves.left.and.right"
            } else {
                statusLine.title = L("Not Connected", "연결 안 됨")
                toggleItem.title = L("Connect", "연결")
                toggleItem.isEnabled = true
            }
        case .authorizing:
            statusLine.title = L("Waiting for password…", "암호 확인 중…")
            toggleItem.title = L("Connect", "연결")
            toggleItem.isEnabled = false
        case .connecting:
            statusLine.title = L("Connecting…", "연결 중…")
            toggleItem.title = L("Cancel", "취소")
            toggleItem.isEnabled = true
            symbol = "iphone"
        case let .connected(address, interface, since):
            statusLine.title = L("Connected", "연결됨") + " · " + elapsed(since)
            detail = address.isEmpty ? interface : "\(address) (\(interface))"
            if let primary = primaryInterface(), primary != interface { hint = otherNetworkHint }
            toggleItem.title = L("Disconnect", "연결 해제")
            toggleItem.isEnabled = true
            symbol = "iphone.radiowaves.left.and.right"
        case .disconnecting:
            if let started = disconnectStarted, Date().timeIntervalSince(started) > 10 {
                detail = L("This is taking a while. Quitting the app also disconnects.",
                           "해제가 늦어지고 있습니다. 앱을 종료하면 연결도 끊깁니다.")
            }
            statusLine.title = L("Disconnecting…", "해제 중…")
            toggleItem.title = L("Disconnect", "연결 해제")
            toggleItem.isEnabled = false
            symbol = "iphone"
        case let .failed(message):
            statusLine.title = L("Connection Failed", "연결 실패")
            detail = message
            toggleItem.title = L("Try Again", "다시 연결")
            toggleItem.isEnabled = true
        }

        detailLine.title = detail ?? ""
        detailLine.isHidden = detail == nil
        hintLine.title = hint ?? ""
        hintLine.isHidden = hint == nil

        if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "TetherBar") {
            image.isTemplate = true
            statusItem.button?.image = image
            statusItem.button?.title = ""
        } else {
            statusItem.button?.image = nil
            statusItem.button?.title = "Tether"
        }
    }

    private func elapsed(_ since: Date) -> String {
        let minutes = Int(Date().timeIntervalSince(since)) / 60
        if minutes < 1 { return L("just now", "방금") }
        if minutes < 60 { return L("\(minutes) min", "\(minutes)분") }
        return L("\(minutes / 60) h \(minutes % 60) min", "\(minutes / 60)시간 \(minutes % 60)분")
    }

    private func shellQuote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func appleScriptEscape(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
}

let app = NSApplication.shared
let controller = Controller()
app.delegate = controller
app.setActivationPolicy(.accessory)
app.run()
