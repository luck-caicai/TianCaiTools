import AppKit
import ImageIO
import Darwin

/// The resident owns capture, disk access and paste. This child only renders bounded previews.
final class ClipboardUIProcess: ClipboardPanelPresenting {
    var onSearch: ((String) -> Void)?
    var onChoose: ((String, Bool) -> Void)?
    var onPin: ((String, Bool) -> Void)?
    var onDelete: ((String) -> Void)?
    var onClear: (() -> Void)?
    var onPause: (() -> Void)?
    var onDismiss: (() -> Void)?
    var requestImage: ((String, @escaping (CGImage?) -> Void) -> Void)?
    var requestText: ((String, @escaping (String?) -> Void) -> Void)?
    private(set) var isVisible = false
    private(set) var query = ""
    private(set) var readyLatencyMilliseconds: Double = 0
    private let executable: URL
    var childArguments: [String] = []
    private var process: Process?
    private var retiring: [Process] = []
    private var channel: ClipboardUIChannel?
    private var session = UUID()
    private var started: TimeInterval = 0
    private var ready = false
    private var knownIDs = Set<String>()
    private var clearCompletion: ((Bool) -> Void)?
    private var shortcutCompletion: ((ClipboardHotKey?) -> Void)?

    init(executableURL: URL? = nil) {
        executable = executableURL ?? Bundle.main.bundleURL.appendingPathComponent(
            "Contents/Helpers/CtrlSwitchClipboardUI.app/Contents/MacOS/CtrlSwitchClipboardUI")
    }
    var uiProcessIDs: [pid_t] {
        (retiring + [process].compactMap { $0 }).filter(\.isRunning).map(\.processIdentifier)
    }
    func ownsProcess(_ pid: pid_t) -> Bool { uiProcessIDs.contains(pid) }
    var isReadyForPaste: Bool {
        guard !isVisible, uiProcessIDs.isEmpty else { return false }
        let pids = Set(retiring.map(\.processIdentifier))
        guard !pids.isEmpty else { return true }
        let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        return !windows.contains { row in
            (row[kCGWindowOwnerPID as String] as? NSNumber).map { pids.contains($0.int32Value) } == true
        }
    }
    func show(hotKey: String, canPaste: Bool) {
        hide(); isVisible = true
        guard start() else { fail(); return }
        channel?.send(ClipboardUIMessage(kind: "show", flag: canPaste, text: hotKey))
        let token = session
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, self.session == token, self.isVisible, !self.ready else { return }; self.fail()
        }
    }
    func hide() {
        session = UUID(); isVisible = false; query = ""; ready = false; knownIDs.removeAll()
        channel?.close(); channel = nil
        if let child = process {
            retiring.append(child)
            if child.isRunning {
                child.terminate()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak child] in
                    if let child, child.isRunning { _ = kill(child.processIdentifier, SIGKILL) }
                }
            }
        }
        process = nil
        let clear = clearCompletion; let shortcut = shortcutCompletion
        clearCompletion = nil; shortcutCompletion = nil
        clear?(false); shortcut?(nil)
    }
    func setEntries(_ entries: [ClipboardEntry]) {
        guard isVisible else { return }
        knownIDs = Set(entries.map(\.id))
        channel?.send(ClipboardUIMessage(kind: "entries", entries: entries))
    }
    func updateStatus(_ snapshot: ClipboardSnapshot, paused: Bool) {
        guard isVisible else { return }
        channel?.send(ClipboardUIMessage(kind: "status", flag: paused, snapshot: snapshot))
    }
    func showMessage(_ text: String) { channel?.send(ClipboardUIMessage(kind: "message", text: text)) }
    func confirmClear(keepingPinned: Bool, completion: @escaping (Bool) -> Void) {
        hide(); clearCompletion = completion
        guard start() else { fail(); return }
        channel?.send(ClipboardUIMessage(kind: "confirmClear", flag: keepingPinned))
    }
    func recordShortcut(_ current: ClipboardHotKey, completion: @escaping (ClipboardHotKey?) -> Void) {
        hide(); shortcutCompletion = completion
        guard start() else { fail(); return }
        channel?.send(ClipboardUIMessage(kind: "recordShortcut", hotKey: current))
    }
    private func start() -> Bool {
        retiring.removeAll { !$0.isRunning }
        let token = UUID(); session = token; started = ProcessInfo.processInfo.systemUptime
        let child = Process(), toUI = Pipe(), fromUI = Pipe()
        child.executableURL = executable; child.arguments = childArguments
        child.standardInput = toUI.fileHandleForReading; child.standardOutput = fromUI.fileHandleForWriting
        child.standardError = FileHandle.nullDevice
        child.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.session == token else { return }; self.fail()
            }
        }
        process = child
        do { try child.run() }
        catch {
            process = nil
            try? toUI.fileHandleForReading.close(); try? toUI.fileHandleForWriting.close()
            try? fromUI.fileHandleForReading.close(); try? fromUI.fileHandleForWriting.close()
            return false
        }
        try? toUI.fileHandleForReading.close(); try? fromUI.fileHandleForWriting.close()
        channel = ClipboardUIChannel(input: fromUI.fileHandleForReading, output: toUI.fileHandleForWriting,
            onMessage: { [weak self] message in
                guard let self, self.session == token else { return }; self.receive(message, token: token)
            }, onClosed: { [weak self] in
                guard let self, self.session == token else { return }; self.fail()
            })
        return true
    }
    private func fail() { hide(); onDismiss?() }
    private func receive(_ message: ClipboardUIMessage, token: UUID) {
        switch message.kind {
        case "ready":
            ready = true; readyLatencyMilliseconds = (ProcessInfo.processInfo.systemUptime - started) * 1000
        case "query" where isVisible:
            query = String((message.text ?? "").prefix(4096)); onSearch?(query)
        case "choose" where isVisible:
            if let id = message.id, knownIDs.contains(id) { onChoose?(id, message.flag == true) }
        case "pin" where isVisible:
            if let id = message.id, knownIDs.contains(id) { onPin?(id, message.flag == true) }
        case "delete" where isVisible:
            if let id = message.id, knownIDs.contains(id) { onDelete?(id) }
        case "clear" where isVisible: onClear?()
        case "pause" where isVisible: onPause?()
        case "dismiss": onDismiss?()
        case "clearResult":
            let completion = clearCompletion; clearCompletion = nil
            hide(); completion?(message.flag == true)
        case "shortcutResult":
            let completion = shortcutCompletion; shortcutCompletion = nil
            let value = message.hotKey.flatMap { $0.isValid ? $0 : nil }
            hide(); completion?(value)
        case "imageRequest" where isVisible:
            guard let id = message.id, let request = message.request else { return }
            guard knownIDs.contains(id) else { channel?.send(ClipboardUIMessage(kind: "image", request: request)); return }
            requestImage?(id) { [weak self] image in
                guard let self, self.session == token else { return }
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    let data = image.flatMap(Self.encodeThumbnail)
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.session == token else { return }
                        self.channel?.send(ClipboardUIMessage(kind: "image", request: request, image: data))
                    }
                }
            }
        case "textRequest" where isVisible:
            guard let id = message.id, let request = message.request else { return }
            guard knownIDs.contains(id) else { channel?.send(ClipboardUIMessage(kind: "text", request: request)); return }
            requestText?(id) { [weak self] text in
                guard let self, self.session == token else { return }
                self.channel?.send(ClipboardUIMessage(kind: "text", request: request, text: text))
            }
        default: break
        }
    }
    private static func encodeThumbnail(_ image: CGImage) -> Data? {
        autoreleasepool {
            guard image.width <= 320, image.height <= 320 else { return nil }
            let buffer = NSMutableData()
            guard let output = CGImageDestinationCreateWithData(buffer, "public.png" as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(output, image, nil)
            guard CGImageDestinationFinalize(output), buffer.length <= 192 * 1024 else { return nil }
            return buffer as Data
        }
    }
    deinit { channel?.close(); if let process, process.isRunning { process.terminate() } }
}
