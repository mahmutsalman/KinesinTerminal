// Kinesin Terminal: a small terminal for Claude Code sessions.
//
// Swift does only what a web page cannot: start shells (pseudo-terminals), read and write them, and keep the saved
// state on disk. Everything you see (tabs, terminal, notes, colours) is web/index.html, drawn with xterm.js.
//
// 🔴 No local server on purpose. A server that starts shells can be reached by any web page open in Chrome.
// The page talks to Swift through WKWebView's message bridge, which only this window can use.

import Cocoa
import WebKit
import Darwin
import AVFoundation

// MARK: - Files

enum Files {
    static let folder: URL = {
        if let path = ProcessInfo.processInfo.environment["KINESIN_TERMINAL_DATA"], path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Kinesin Terminal", isDirectory: true)
    }()
    static let state = folder.appendingPathComponent("state.json")
    static let previous = folder.appendingPathComponent("state.json.previous")
    static let log = folder.appendingPathComponent("kinesin-terminal.log")
    /// Pictures and voice notes, one folder per tab. Removing one moves it to `media/.removed`, never deletes it.
    static let media = folder.appendingPathComponent("media", isDirectory: true)

    static func safe(_ name: String) -> String {
        String(name.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0) }
            .map(Character.init)).replacingOccurrences(of: "..", with: "")
    }
    static func mediaFile(tab: String, file: String) -> URL {
        media.appendingPathComponent(safe(tab), isDirectory: true).appendingPathComponent(safe(file))
    }
    static func stamp() -> String {
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"; return f.string(from: Date())
    }
    static let tabSessions = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".claude/tab-sessions.json")

    static func readState() -> String {
        for url in [state, previous] {
            if let data = try? Data(contentsOf: url),
               (try? JSONSerialization.jsonObject(with: data)) != nil,
               let text = String(data: data, encoding: .utf8) { return text }
        }
        return "null"
    }

    /// Write the new copy next to the old one, keep the old one as `.previous`, never a half-written file.
    static func writeState(_ text: String) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard let data = text.data(using: .utf8), (try? JSONSerialization.jsonObject(with: data)) != nil else { return }
        let temp = folder.appendingPathComponent("state.json.writing")
        do {
            try data.write(to: temp)
            if FileManager.default.fileExists(atPath: state.path) {
                try? FileManager.default.removeItem(at: previous)
                try? FileManager.default.copyItem(at: state, to: previous)
            }
            _ = try FileManager.default.replaceItemAt(state, withItemAt: temp)
        } catch {
            log("🔴 could not save: \(error.localizedDescription)")
        }
    }

    static func log(_ line: String) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date())
        let text = "\(stamp) \(line)\n"
        if let handle = try? FileHandle(forWritingTo: log) {
            handle.seekToEndOfFile(); handle.write(text.data(using: .utf8)!); try? handle.close()
        } else {
            try? text.write(to: log, atomically: true, encoding: .utf8)
        }
    }
}

// MARK: - One shell

final class Pty {
    let id: String
    let fd: Int32
    let pid: pid_t
    let tty: String
    private var source: DispatchSourceRead?
    private var pending = Data()
    private var flushScheduled = false
    var onData: ((String, Data) -> Void)?
    var initialInput: String?
    private var quietTimer: DispatchWorkItem?

    func sendInitialInput() {
        guard let input = initialInput else { return }
        initialInput = nil
        quietTimer?.cancel()
        write(Data(input.utf8))
    }
    var onExit: ((String) -> Void)?

    init?(id: String, cwd: String, cols: Int, rows: Int) {
        self.id = id
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let shellName = (shell as NSString).lastPathComponent

        var env = ProcessInfo.processInfo.environment
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["TERM_PROGRAM"] = "KinesinTerminal"
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        env.removeValue(forKey: "KINESIN_TERMINAL_DATA")
        // Opened from inside another terminal, the app inherits that terminal's settings. Ghostty's point into an app
        // that is gone: TERMINFO there breaks programs that draw (vim, less, Claude), so they never reach a shell.
        for key in env.keys where key.hasPrefix("GHOSTTY_") || key.hasPrefix("ITERM_") || key == "TERMINFO"
            || key == "TERM_SESSION_ID" || key == "CLAUDE_CODE_CHILD_NOTES_DIR" || key == "CLAUDECODE" {
            env.removeValue(forKey: key)
        }
        for key in ["XDG_DATA_DIRS", "MANPATH", "PATH"] {
            if let value = env[key] {
                env[key] = value.split(separator: ":", omittingEmptySubsequences: false)
                    .filter { !$0.contains("Ghostty") && !$0.contains("rm-guard") }.joined(separator: ":")
            }
        }

        // Everything the child needs is built BEFORE fork: after fork only C calls are safe.
        let argv: [UnsafeMutablePointer<CChar>?] = [strdup("-" + shellName), nil]
        let envp: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        let shellPath = strdup(shell)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var isDir: ObjCBool = false
        let dir = FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir) && isDir.boolValue ? cwd : home
        let dirC = strdup(dir)
        defer {
            argv.forEach { free($0) }; envp.forEach { free($0) }; free(shellPath); free(dirC)
        }

        var size = winsize(ws_row: UInt16(max(rows, 2)), ws_col: UInt16(max(cols, 10)), ws_xpixel: 0, ws_ypixel: 0)
        var master: Int32 = -1
        var name = [CChar](repeating: 0, count: 128)
        let pid = forkpty(&master, &name, nil, &size)
        if pid < 0 { return nil }
        if pid == 0 {
            chdir(dirC)
            execve(shellPath, argv, envp)
            _exit(127)
        }
        self.fd = master
        self.pid = pid
        self.tty = (String(cString: name) as NSString).lastPathComponent
        _ = fcntl(master, F_SETFL, fcntl(master, F_GETFL) | O_NONBLOCK)
    }

    func start() {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in self?.readAvailable() }
        source.setCancelHandler { [fd] in close(fd) }
        self.source = source
        source.resume()
    }

    private func readAvailable() {
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count > 0 {
                pending.append(buffer, count: count)
                if pending.count > 1_000_000 { flush() }
                continue
            }
            if count == 0 || (count < 0 && errno != EAGAIN && errno != EINTR) {
                flush()
                finish()
            }
            break
        }
        if !flushScheduled && !pending.isEmpty {
            flushScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.008) { [weak self] in self?.flush() }
        }
    }

    private func flush() {
        flushScheduled = false
        guard !pending.isEmpty else { return }
        let chunk = pending
        pending = Data()
        onData?(id, chunk)
        if initialInput != nil {
            quietTimer?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.sendInitialInput() }
            quietTimer = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
        }
    }

    private var finished = false
    private func finish() {
        guard !finished else { return }
        finished = true
        source?.cancel()
        source = nil
        var status: Int32 = 0
        waitpid(pid, &status, WNOHANG)
        onExit?(id)
    }

    func write(_ data: Data) {
        data.withUnsafeBytes { raw in
            guard var base = raw.baseAddress else { return }
            var left = raw.count
            while left > 0 {
                let written = Darwin.write(fd, base, left)
                if written < 0 {
                    if errno == EAGAIN || errno == EINTR { usleep(1000); continue }
                    return
                }
                left -= written
                base = base.advanced(by: written)
            }
        }
    }

    func resize(cols: Int, rows: Int) {
        var size = winsize(ws_row: UInt16(max(rows, 2)), ws_col: UInt16(max(cols, 10)), ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(fd, TIOCSWINSZ, &size)
    }

    /// Hang up: the shell and everything in it get SIGHUP, as when a Ghostty tab closes.
    func hangUp() {
        let front = tcgetpgrp(fd)
        if front > 0 && front != pid { kill(-front, SIGHUP) }
        kill(-pid, SIGHUP)
        kill(pid, SIGHUP)
    }

    /// Close our end of the terminal, as a closing window does. Claude stops on this, not on SIGHUP alone
    /// (measured: after SIGHUP it was still alive 4 s later, while the connection stayed open).
    func closeConnection() {
        // Close it HERE: the cancel handler runs on the main queue, which the quit wait is blocking.
        if let source { source.setCancelHandler {}; source.cancel(); self.source = nil }
        close(fd)
    }

    /// Every process group that may still hold a conversation (the shell's and the one in front).
    var groups: [pid_t] {
        let front = tcgetpgrp(fd)
        return front > 0 && front != pid ? [pid, front] : [pid]
    }

    /// The program in front (the shell itself, or `claude`, `vim`, …).
    var foreground: (pid: pid_t, name: String)? {
        let group = tcgetpgrp(fd)
        guard group > 0 else { return nil }
        return (group, Self.processName(group))
    }

    static func processName(_ pid: pid_t) -> String {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        if proc_pidpath(pid, &path, UInt32(path.count)) > 0 {
            return (String(cString: path) as NSString).lastPathComponent
        }
        var name = [CChar](repeating: 0, count: 256)
        proc_name(pid, &name, UInt32(name.count))
        return String(cString: name)
    }

    static func directory(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafePointer(to: &info.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
    }
}

// MARK: - Window dragging

/// Remembers the last mouse press, so a "drag the window" message from the page can hand it to macOS.
final class DragWebView: WKWebView {
    var lastPress: NSEvent?
    override func mouseDown(with event: NSEvent) {
        lastPress = event
        super.mouseDown(with: event)
    }
}

// MARK: - First launch: optional import from Ghostty Kinesin (a Ghostty fork). Does nothing if its files are absent.

enum GhosttyImport {
    static func tabs() -> [[String: Any]] {
        guard !FileManager.default.fileExists(atPath: Files.state.path) else { return [] }
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Ghostty")
        func read(_ name: String) -> Any? {
            (try? Data(contentsOf: folder.appendingPathComponent(name))).flatMap { try? JSONSerialization.jsonObject(with: $0) }
        }
        guard let list = read("claude-open-tabs.json") as? [String: Any],
              let tabs = list["tabs"] as? [[String: Any]] else { return [] }
        let names = read("claude-names.json") as? [String: String] ?? [:]
        let colors = read("claude-session-colors.json") as? [String: [String: Any]] ?? [:]
        return tabs.sorted { ($0["order"] as? Int ?? 0) < ($1["order"] as? Int ?? 0) }.compactMap { tab in
            guard let sid = tab["sessionID"] as? String else { return nil }
            var out: [String: Any] = ["title": tab["title"] as? String ?? ""]
            if let cwd = tab["cwd"] as? String { out["cwd"] = cwd; out["claude"] = ["id": sid, "cwd": cwd] }
            else { out["claude"] = ["id": sid] }
            if let name = names[sid] { out["name"] = name }
            if let hex = colors[sid]?["hex"] as? String { out["color"] = hex }
            return out
        }
    }
}

// MARK: - Window

/// `kt-media://<tab>/<file>`: lets the page show pictures saved outside the app bundle, and nothing else.
final class MediaScheme: NSObject, WKURLSchemeHandler {
    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url, let tab = url.host else { task.didFailWithError(URLError(.badURL)); return }
        let file = Files.mediaFile(tab: tab, file: url.lastPathComponent)
        guard let data = try? Data(contentsOf: file) else { task.didFailWithError(URLError(.fileDoesNotExist)); return }
        let type: String
        switch file.pathExtension.lowercased() {
        case "png": type = "image/png"
        case "jpg", "jpeg": type = "image/jpeg"
        case "gif": type = "image/gif"
        case "webp": type = "image/webp"
        case "heic": type = "image/heic"
        case "m4a": type = "audio/mp4"
        default: type = "application/octet-stream"
        }
        task.didReceive(URLResponse(url: url, mimeType: type, expectedContentLength: data.count, textEncodingName: nil))
        task.didReceive(data)
        task.didFinish()
    }
    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}

/// Voice notes: recorded and played by macOS itself (AVFoundation), not the web page.
final class Voice: NSObject, AVAudioPlayerDelegate {
    var recorder: AVAudioRecorder?
    var recordingTab: String?
    var recordingFile: String?
    var player: AVAudioPlayer?
    var playing: String?
    var onFinishedPlaying: (() -> Void)?

    func start(tab: String, done: @escaping (String?) -> Void) {
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            DispatchQueue.main.async {
                guard granted else { done("Microphone not allowed: System Settings → Privacy & Security → Microphone"); return }
                let name = "voice-\(Files.stamp()).m4a"
                let url = Files.mediaFile(tab: tab, file: name)
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100,
                                               AVNumberOfChannelsKey: 1, AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue]
                guard let recorder = try? AVAudioRecorder(url: url, settings: settings), recorder.record() else {
                    done("Could not start recording"); return
                }
                self.recorder = recorder
                self.recordingTab = tab
                self.recordingFile = name
                done(nil)
            }
        }
    }

    /// Returns (tab, file, seconds) of what was recorded.
    func stop() -> (String, String, Double)? {
        guard let recorder, let tab = recordingTab, let file = recordingFile else { return nil }
        let seconds = recorder.currentTime
        recorder.stop()
        self.recorder = nil
        recordingTab = nil
        recordingFile = nil
        return (tab, file, seconds)
    }

    func play(tab: String, file: String) -> Bool {
        player?.stop()
        guard let player = try? AVAudioPlayer(contentsOf: Files.mediaFile(tab: tab, file: file)) else { return false }
        player.delegate = self
        self.player = player
        playing = file
        return player.play()
    }

    func stopPlaying() {
        player?.stop()
        player = nil
        playing = nil
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        playing = nil
        onFinishedPlaying?()
    }
}

final class Bridge: NSObject, WKScriptMessageHandler {
    let voice = Voice()
    weak var web: WKWebView?
    var ptys: [String: Pty] = [:]
    /// Set once macOS says it is shutting down, or the app is quitting. From then on nothing the page reports is
    /// saved: programs are being stopped, and that must never be written down as "you closed them".
    var frozen = false

    func send(_ script: String) {
        web?.evaluateJavaScript(script, completionHandler: nil)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        let id = body["id"] as? String ?? ""
        switch type {
        case "open":
            guard ptys[id] == nil else { return }
            let cwd = (body["cwd"] as? String).map { NSString(string: $0).expandingTildeInPath }
                ?? FileManager.default.homeDirectoryForCurrentUser.path
            guard let pty = Pty(id: id, cwd: cwd, cols: body["cols"] as? Int ?? 100, rows: body["rows"] as? Int ?? 30)
            else { Files.log("🔴 could not start a shell for \(id)"); return }
            pty.onData = { [weak self] id, data in
                self?.send("KT.data(\(Self.js(id)),\(Self.js(data.base64EncodedString())))")
            }
            pty.onExit = { [weak self] id in
                self?.ptys.removeValue(forKey: id)
                self?.send("KT.exited(\(Self.js(id)))")
            }
            ptys[id] = pty
            pty.start()
            if let input = body["input"] as? String, !input.isEmpty {
                // Typed once the shell has drawn its prompt: its output has been quiet for 0.3 s. Typed earlier,
                // zsh echoes it above the prompt and it shows twice.
                pty.initialInput = input
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { pty.sendInitialInput() }
            }
        case "input":
            if let text = body["data"] as? String { ptys[id]?.write(Data(text.utf8)) }
        case "binary":
            if let text = body["data"] as? String { ptys[id]?.write(Data(text.unicodeScalars.map { UInt8($0.value & 0xff) })) }
        case "resize":
            ptys[id]?.resize(cols: body["cols"] as? Int ?? 80, rows: body["rows"] as? Int ?? 24)
        case "close":
            ptys[id]?.hangUp()
        case "save":
            if !frozen, let text = body["state"] as? String { Files.writeState(text) }
        case "canResume":
            let session = body["session"] as? String ?? ""
            let ok = !session.isEmpty && !Bridge.runningConversations().contains(session)
            let quiet = body["quiet"] as? Bool ?? false
            send("KT.resumeAllowed(\(Self.js(id)),\(ok),\(quiet))")
        case "saveNow":
            if let text = body["state"] as? String {
                Files.writeState(text)
                let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
                Files.log("saved by hand")
                send("KT.saved(\(Self.js(f.string(from: Date()))))")
            }
        case "reviveAll":
            let wanted = body["sessions"] as? [String] ?? []
            let running = Bridge.runningConversations()
            let allowed = wanted.filter { !running.contains($0) }
            Files.log("revive all: \(allowed.count) of \(wanted.count) (the rest are running somewhere)")
            send("KT.reviveAllowed(\(Self.jsonText(allowed)),\(wanted.count - allowed.count))")
        case "saveImage":
            guard let b64 = body["data"] as? String, let data = Data(base64Encoded: b64) else { return }
            let ext = Files.safe(body["ext"] as? String ?? "png").lowercased()
            let name = "image-\(Files.stamp())-\(Int.random(in: 100...999)).\(ext.isEmpty ? "png" : ext)"
            let url = Files.mediaFile(tab: id, file: name)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            do {
                try data.write(to: url)
                send("KT.added(\(Self.js(id)),\(Self.jsonText(["type": "image", "file": name, "at": Date().timeIntervalSince1970])))")
            } catch {
                send("KT.toast(\(Self.js("Could not save the picture: " + error.localizedDescription)))")
            }
        case "recordStart":
            if voice.recorder != nil { return }
            voice.start(tab: id) { [weak self] problem in
                if let problem { self?.send("KT.recording(null)"); self?.send("KT.toast(\(Self.js(problem)))") }
                else { self?.send("KT.recording(\(Self.js(id)))") }
            }
        case "recordStop":
            if let (tab, file, seconds) = voice.stop() {
                send("KT.recording(null)")
                if seconds < 0.5 {
                    try? FileManager.default.removeItem(at: Files.mediaFile(tab: tab, file: file))
                    send("KT.toast('Too short, not kept')")
                } else {
                    send("KT.added(\(Self.js(tab)),\(Self.jsonText(["type": "audio", "file": file, "seconds": seconds, "at": Date().timeIntervalSince1970])))")
                }
            }
        case "play":
            let file = body["file"] as? String ?? ""
            if voice.playing == file { voice.stopPlaying(); send("KT.playing(null)") }
            else if voice.play(tab: id, file: file) { send("KT.playing(\(Self.js(file)))") }
            else { send("KT.toast('Could not play this voice note')") }
        case "removeItem":
            // Never deleted: moved aside, so a slip of the mouse can be undone by hand.
            let file = body["file"] as? String ?? ""
            let from = Files.mediaFile(tab: id, file: file)
            let aside = Files.media.appendingPathComponent(".removed", isDirectory: true)
            try? FileManager.default.createDirectory(at: aside, withIntermediateDirectories: true)
            try? FileManager.default.moveItem(at: from, to: aside.appendingPathComponent(Files.safe(id) + "-" + Files.safe(file)))
        case "openItem":
            NSWorkspace.shared.open(Files.mediaFile(tab: id, file: body["file"] as? String ?? ""))
        case "dragWindow":
            // The page saw a press on an empty part of the top bar. Hand the same press to macOS, which then moves
            // the window (to another monitor too) for as long as the button stays down.
            if let web = web as? DragWebView, let press = web.lastPress, NSEvent.pressedMouseButtons & 1 != 0 {
                web.window?.performDrag(with: press)
            } else {
                Files.log("window drag skipped: press=\((web as? DragWebView)?.lastPress != nil) button=\(NSEvent.pressedMouseButtons)")
            }
        case "zoomWindow":
            web?.window?.zoom(nil)
        case "log":
            if let text = body["text"] as? String { Files.log(text) }
        case "copy":
            if let text = body["text"] as? String {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        default:
            break
        }
    }

    /// Every 2 s: what runs in each tab, its folder, and which Claude conversation (from the SessionStart hook).
    func report() {
        guard !frozen else { return }
        var sessions: [String: [String: Any]] = [:]
        if let data = try? Data(contentsOf: Files.tabSessions),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] {
            sessions = object
        }
        var out: [[String: Any]] = []
        for (id, pty) in ptys {
            var item: [String: Any] = ["id": id]
            let front = pty.foreground
            item["program"] = front?.name ?? ""
            if let cwd = Pty.directory(of: pty.pid) { item["cwd"] = cwd }
            // A conversation counts only if its `claude` is alive AND is what this tab is showing right now.
            if let entry = sessions[pty.tty], let sid = entry["session_id"] as? String,
               let cpid = entry["pid"] as? Int, kill(pid_t(cpid), 0) == 0,
               let front, front.name == "claude" || front.name == "node" || front.pid == pid_t(cpid) {
                item["claude"] = sid
                if let cwd = entry["cwd"] as? String { item["claudeCwd"] = cwd }
            }
            out.append(item)
        }
        guard let data = try? JSONSerialization.data(withJSONObject: out),
              let text = String(data: data, encoding: .utf8) else { return }
        send("KT.report(\(text))")
    }

    /// Conversations running anywhere on this Mac (any terminal): never resume one of these a second time.
    static func runningConversations() -> Set<String> {
        guard let data = try? Data(contentsOf: Files.tabSessions),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] else { return [] }
        var ids = Set<String>()
        for entry in object.values {
            if let sid = entry["session_id"] as? String, let pid = entry["pid"] as? Int,
               kill(pid_t(pid), 0) == 0, ["claude", "node"].contains(Pty.processName(pid_t(pid))) {
                ids.insert(sid)
            }
        }
        // Also anything started as `claude --resume <id>` (its hook may not have run yet).
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-axo", "command="]
        let pipe = Pipe()
        task.standardOutput = pipe
        try? task.run()
        let text = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        task.waitUntilExit()
        for line in text.split(separator: "\n") where line.contains("--resume ") {
            if let last = line.split(separator: " ").last, last.count >= 32 { ids.insert(String(last)) }
        }
        return ids
    }

    static func jsonText(_ value: Any) -> String {
        (try? JSONSerialization.data(withJSONObject: value)).flatMap { String(data: $0, encoding: .utf8) } ?? "null"
    }

    static func js(_ text: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: [text])
        let array = data.flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"
        return String(array.dropFirst().dropLast())
    }

    func freeze(_ why: String) {
        guard !frozen else { return }
        Files.log("frozen: \(why)")
        frozen = true
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, WKNavigationDelegate {
    var window: NSWindow!
    var web: WKWebView!
    let bridge = Bridge()
    var timer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Files.log("launch \(ProcessInfo.processInfo.processIdentifier)")
        let config = WKWebViewConfiguration()
        let controller = WKUserContentController()
        controller.add(bridge, name: "kt")
        let running = Array(Bridge.runningConversations())
        bridge.voice.onFinishedPlaying = { [weak self] in self?.bridge.send("KT.playing(null)") }
        let boot = "window.KT_SAVED = \(Files.readState()); window.KT_RUNNING = \(jsonText(running));"
            + " window.KT_IMPORT = \(jsonText(GhosttyImport.tabs()));"
            + " window.KT_HOME = \(Bridge.js(FileManager.default.homeDirectoryForCurrentUser.path));"
        controller.addUserScript(WKUserScript(source: boot, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        config.userContentController = controller
        config.setURLSchemeHandler(MediaScheme(), forURLScheme: "kt-media")
        config.preferences.setValue(true, forKey: "developerExtrasEnabled")

        web = DragWebView(frame: .zero, configuration: config)
        web.navigationDelegate = self
        web.setValue(false, forKey: "drawsBackground")
        bridge.web = web

        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1300, height: 820),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.title = "Kinesin Terminal"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.backgroundColor = NSColor(red: 0.11, green: 0.12, blue: 0.15, alpha: 1)
        window.contentView = web
        window.delegate = self
        window.setFrameAutosaveName("KinesinTerminalMain")
        if !window.setFrameUsingName("KinesinTerminalMain") { window.center() }

        let page = Bundle.main.resourceURL!.appendingPathComponent("web/index.html")
        web.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
        window.makeKeyAndOrderFront(nil)

        buildMenu()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.bridge.report() }

        // 🔴 A shutdown stops programs before it asks apps to quit: stop recording the moment it is announced.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.bridge.freeze("macOS is shutting down, restarting or logging out") }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        _ = bridge.voice.stop()
        bridge.freeze("quitting")
        // 🔴 Wait (up to 4 s) until every Claude has really exited. Quitting at once let a reopen 1 s later find
        // them still alive, so 6 tabs said "still open in another terminal" about conversations nobody had open.
        let groups = bridge.ptys.values.flatMap { $0.groups }
        for pty in bridge.ptys.values { pty.hangUp(); pty.closeConnection() }
        let deadline = Date().addingTimeInterval(4)
        while Date() < deadline && groups.contains(where: { kill(-$0, 0) == 0 || kill($0, 0) == 0 }) {
            while waitpid(-1, nil, WNOHANG) > 0 {}   // a finished shell stays "alive" (a zombie) until collected
            usleep(50_000)
        }
        let left = groups.filter { kill(-$0, 0) == 0 || kill($0, 0) == 0 }.count
        if left > 0 { Files.log("quit: \(left) process groups still alive after 4 s") }
        return .terminateNow
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Test hook: `KINESIN_TERMINAL_TEST_IMAGE=<png>` feeds one picture through the same path a paste takes.
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let n = ProcessInfo.processInfo.environment["KINESIN_TERMINAL_TEST_REVIVE"].flatMap(Int.init) {
            // Test hook: press Revive All n times, 3 s after launch (Claude still starting = the risky moment).
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                self?.bridge.send("for (let i = 0; i < \(n); i++) KT.command('reviveAll')")
            }
        }
        guard let path = ProcessInfo.processInfo.environment["KINESIN_TERMINAL_TEST_IMAGE"],
              let data = FileManager.default.contents(atPath: path) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.bridge.send("KT.testPicture(\(Bridge.js(data.base64EncodedString())))")
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        bridge.send("KT.focusTerminal && KT.focusTerminal()")
    }

    private func jsonText(_ value: Any) -> String {
        (try? JSONSerialization.data(withJSONObject: value)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
    }

    // MARK: Menu

    @objc func menuAction(_ sender: NSMenuItem) {
        guard let command = sender.representedObject as? String else { return }
        bridge.send("KT.command(\(Bridge.js(command)))")
    }

    private func item(_ title: String, _ command: String, _ key: String, _ mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(menuAction(_:)), keyEquivalent: key)
        item.keyEquivalentModifierMask = mods
        item.representedObject = command
        item.target = self
        return item
    }

    private func buildMenu() {
        let main = NSMenu()

        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Kinesin Terminal", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Kinesin Terminal", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Quit Kinesin Terminal", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        main.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = appMenu

        let file = NSMenu(title: "Shell")
        file.addItem(item("New Tab", "newTab", "t"))
        file.addItem(item("Close Tab", "closeTab", "w"))
        file.addItem(.separator())
        file.addItem(item("Rename Tab…", "renameTab", "r", [.command, .shift]))
        file.addItem(.separator())
        file.addItem(item("Save Tabs Now", "saveNow", "s"))
        file.addItem(item("Revive All Sessions", "reviveAll", "r", [.command, .option]))
        main.addItem(withTitle: "Shell", action: nil, keyEquivalent: "").submenu = file

        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(.separator())
        edit.addItem(item("Find…", "find", "f"))
        main.addItem(withTitle: "Edit", action: nil, keyEquivalent: "").submenu = edit

        let view = NSMenu(title: "View")
        view.addItem(item("Notes", "toggleNotes", "n", [.command, .shift]))
        view.addItem(.separator())
        view.addItem(item("Bigger Text", "fontUp", "="))
        view.addItem(item("Bigger Text", "fontUp", "+"))
        view.addItem(item("Smaller Text", "fontDown", "-"))
        view.addItem(item("Normal Size Text", "fontReset", "0"))
        view.addItem(.separator())
        view.addItem(item("Clear Screen", "clear", "k"))
        main.addItem(withTitle: "View", action: nil, keyEquivalent: "").submenu = view

        let tabs = NSMenu(title: "Tabs")
        tabs.addItem(item("Next Tab", "nextTab", String(UnicodeScalar(NSRightArrowFunctionKey)!), [.command, .shift]))
        tabs.addItem(item("Previous Tab", "prevTab", String(UnicodeScalar(NSLeftArrowFunctionKey)!), [.command, .shift]))
        tabs.addItem(item("Next Tab", "nextTab", "]", [.command, .shift]))
        tabs.addItem(item("Previous Tab", "prevTab", "[", [.command, .shift]))
        tabs.addItem(item("Next Tab", "nextTab", "\t", [.control]))
        tabs.addItem(item("Previous Tab", "prevTab", "\t", [.control, .shift]))
        tabs.addItem(.separator())
        for n in 1...9 { tabs.addItem(item("Tab \(n)", "tab\(n)", "\(n)")) }
        main.addItem(withTitle: "Tabs", action: nil, keyEquivalent: "").submenu = tabs

        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.miniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.zoom(_:)), keyEquivalent: "")
        windowMenu.addItem(withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        windowMenu.items.last?.keyEquivalentModifierMask = [.command, .control]
        main.addItem(withTitle: "Window", action: nil, keyEquivalent: "").submenu = windowMenu
        NSApp.windowsMenu = windowMenu

        NSApp.mainMenu = main
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
