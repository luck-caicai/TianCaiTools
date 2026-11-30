import AppKit
import ApplicationServices

private final class ClipboardShortcutRecorder: NSButton {
    var hotKey = ClipboardHotKey.standard { didSet { title = hotKey.title } }
    private var recording = false
    override var acceptsFirstResponder: Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame); bezelStyle = .rounded; target = self; action = #selector(beginRecording)
        setAccessibilityLabel("剪贴板历史快捷键")
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func beginRecording() { recording = true; title = "请按组合键…"; window?.makeFirstResponder(self) }
    override func keyDown(with event: NSEvent) { if !capture(event) { super.keyDown(with: event) } }
    override func performKeyEquivalent(with event: NSEvent) -> Bool { capture(event) || super.performKeyEquivalent(with: event) }
    private func capture(_ event: NSEvent) -> Bool {
        guard recording else { return false }
        if event.keyCode == 53 { recording = false; title = hotKey.title; return true }
        let modifiers = UInt64(event.modifierFlags.intersection([.command, .control, .option, .shift]).rawValue)
        let value = ClipboardHotKey(keyCode: event.keyCode, modifiers: modifiers)
        if value.isValid { recording = false; hotKey = value } else { NSSound.beep() }
        return true
    }
}

final class ClipboardController {
    static let pasteEventTag: Int64 = 0x4353435041535445
    var onChanged: (() -> Void)?
    var onWillShow: (() -> Void)?
    var onReleasesDrained: (() -> Void)?
    let panel = ClipboardPanel()
    private let service: ClipboardService
    private let pasteboard: NSPasteboard
    private let allowsAutomaticPaste: Bool
    private let defaults: UserDefaults
    private let focusQueue = DispatchQueue(label: "local.ctrlswitch.clipboard.focus", qos: .userInitiated)
    private let pasteGeneration = ClipboardGeneration()
    private var keys = ClipboardShortcutState()
    private var presentation: UInt64 = 0
    private var searchWork: DispatchWorkItem?
    private var keyboardAvailable = false
    private var sessionActive = true
    private var sourceApplication: NSRunningApplication?
    private var sourceWindow: AXUIElement?
    private var applicationObserver: NSObjectProtocol?
    private var cache: [String: CGImage] = [:]
    private var cacheOrder: [String] = []
    private var waitingImages: [String: [(CGImage?) -> Void]] = [:]
    private var choosing = false
    private var pendingTargetPID: pid_t?
    private(set) var isEnabled: Bool
    private(set) var isPaused: Bool
    private(set) var snapshot = ClipboardService.Snapshot()
    private(set) var lastAction = "none"
    var hotKey: ClipboardHotKey { keys.hotKey }
    var hasPendingReleases: Bool { !keys.held.isEmpty }
    var cacheBytes: Int { cache.values.reduce(0) { $0 + $1.bytesPerRow * $1.height } }

    init(defaults: UserDefaults = .standard, enabled: Bool, root: URL? = nil, pasteboard: NSPasteboard = .general,
         allowsAutomaticPaste: Bool = true) {
        self.defaults = defaults; isEnabled = enabled; isPaused = defaults.bool(forKey: "clipboardPaused")
        self.pasteboard = pasteboard; self.allowsAutomaticPaste = allowsAutomaticPaste
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let location = root ?? support.appendingPathComponent("TianCaiTools/ctrl-switch/Clipboard", isDirectory: true)
        service = ClipboardService(root: location, pasteboard: pasteboard)
        if let data = defaults.data(forKey: "clipboardHotKey"), let value = try? JSONDecoder().decode(ClipboardHotKey.self, from: data), value.isValid { keys.hotKey = value }
        service.onChanged = { [weak self] snapshot in
            guard let self else { return }
            self.snapshot = snapshot
            self.panel.updateStatus(snapshot, paused: self.isPaused)
            if self.panel.isVisible { self.search(immediate: true) }
            self.onChanged?()
        }
        panel.onSearch = { [weak self] _ in self?.cancelPendingSelection(); self?.search(immediate: false) }
        panel.onDismiss = { [weak self] in self?.dismiss() }
        panel.onChoose = { [weak self] id, paste in self?.choose(id, paste: paste) }
        panel.onPin = { [weak self] id, pinned in self?.cancelPendingSelection(); self?.service.setPinned(id, pinned) }
        panel.onDelete = { [weak self] id in self?.cancelPendingSelection(); self?.service.remove(id) }
        panel.onClear = { [weak self] in self?.clearHistory(keepingPinned: true) }
        panel.onPause = { [weak self] in self?.togglePaused() }
        panel.requestImage = { [weak self] id, completion in self?.image(id, completion: completion) }
        panel.requestText = { [weak self] id, completion in self?.service.previewText(id, completion: completion) }
        applicationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let self, let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
            if (self.panel.isVisible && app.processIdentifier != self.sourceApplication?.processIdentifier)
                || (self.pendingTargetPID != nil && app.processIdentifier != self.pendingTargetPID) { self.dismiss() }
        }
        reconcileRecording()
    }
    func setEnabled(_ value: Bool) {
        isEnabled = value; defaults.set(value, forKey: "clipboardHistoryEnabled")
        keys.enabled = value && keyboardAvailable && sessionActive
        if !value { dismiss() }
        reconcileRecording(); onChanged?()
    }
    func togglePaused() {
        cancelPendingSelection()
        isPaused.toggle(); defaults.set(isPaused, forKey: "clipboardPaused")
        reconcileRecording(); panel.updateStatus(snapshot, paused: isPaused); onChanged?()
    }
    func setKeyboardAvailable(_ value: Bool) {
        keyboardAvailable = value; keys.enabled = isEnabled && value && sessionActive
        if !value { interrupt() }
    }
    func setSessionActive(_ value: Bool) {
        guard sessionActive != value else { return }
        sessionActive = value; keys.enabled = isEnabled && keyboardAvailable && value
        if !value { interrupt() }
        reconcileRecording()
    }
    func setInputBypassed(_ value: Bool) {
        keys.bypassed = value
        if value { dismiss() }
    }
    /// Shared keyboard tap: only cached state and an asynchronous UI action.
    func handle(type: CGEventType, event: CGEvent) -> Bool {
        let result = keys.handle(type, key: CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode)),
            flags: event.flags, isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0)
        if result.toggle {
            DispatchQueue.main.async { [weak self] in self?.togglePanel() }
        }
        if result.consume, type == .keyUp, !hasPendingReleases {
            DispatchQueue.main.async { [weak self] in self?.onReleasesDrained?() }
        }
        return result.consume
    }
    func interrupt() { keys.reset(); dismiss() }
    func togglePanel() {
        guard isEnabled, sessionActive, !keys.bypassed else { return }
        if panel.isVisible { dismiss(); return }
        dismiss(); onWillShow?()
        sourceApplication = NSWorkspace.shared.frontmostApplication
        if keyboardAvailable, let app = sourceApplication, app.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            let ax = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(ax, 0.08)
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(ax, kAXFocusedWindowAttribute as CFString, &value) == .success,
               let value, CFGetTypeID(value) == AXUIElementGetTypeID() { sourceWindow = (value as! AXUIElement) }
        }
        panel.show(hotKey: hotKey.title, canPaste: allowsAutomaticPaste && keyboardAvailable && sourceWindow != nil
            && sourceApplication?.processIdentifier != ProcessInfo.processInfo.processIdentifier)
        panel.updateStatus(snapshot, paused: isPaused); search(immediate: true)
        onChanged?()
    }
    func dismiss() { closePanel(cancelPaste: true) }
    private func cancelPendingSelection() {
        guard choosing else { return }
        pasteGeneration.advance(); choosing = false
    }
    private func closePanel(cancelPaste: Bool) {
        if cancelPaste { pasteGeneration.advance(); pendingTargetPID = nil }
        presentation &+= 1; choosing = false
        searchWork?.cancel(); searchWork = nil; service.cancelSearch()
        panel.hide(); cache.removeAll(); cacheOrder.removeAll(); waitingImages.removeAll()
        if cancelPaste { sourceApplication = nil; sourceWindow = nil }
    }
    func stop() {
        dismiss(); service.stop()
        if let applicationObserver { NSWorkspace.shared.notificationCenter.removeObserver(applicationObserver) }
        applicationObserver = nil
    }
    private func reconcileRecording() { service.configure(recording: isEnabled && !isPaused && sessionActive) }
    private func search(immediate: Bool) {
        searchWork?.cancel()
        service.cancelSearch()
        let token = presentation; let query = panel.query
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.presentation == token, self.panel.isVisible else { return }
            self.service.search(query) { [weak self] rows in
                guard let self, self.presentation == token, self.panel.isVisible, self.panel.query == query else { return }
                self.panel.setEntries(rows)
            }
        }
        searchWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (immediate ? 0 : 0.15), execute: work)
    }
    private func image(_ id: String, completion: @escaping (CGImage?) -> Void) {
        if let image = cache[id] { completion(image); return }
        if waitingImages[id] != nil { waitingImages[id]?.append(completion); return }
        waitingImages[id] = [completion]
        let token = presentation
        service.thumbnail(id) { [weak self] image in
            guard let self, self.presentation == token, self.panel.isVisible else { return }
            let callbacks = self.waitingImages.removeValue(forKey: id) ?? []
            if let image {
                let cost = image.bytesPerRow * image.height
                while self.cache.count >= 12 || self.cacheBytes + cost > 4 * 1024 * 1024 {
                    guard let oldest = self.cacheOrder.first else { break }
                    self.cacheOrder.removeFirst(); self.cache.removeValue(forKey: oldest)
                }
                if cost <= 4 * 1024 * 1024 { self.cache[id] = image; self.cacheOrder.append(id) }
            }
            callbacks.forEach { $0(image) }
        }
    }
    private func choose(_ id: String, paste: Bool) {
        guard panel.isVisible, !choosing, !keys.bypassed, sessionActive else { return }
        choosing = true
        let token = presentation; let action = pasteGeneration.advance()
        let clipboardCount = pasteboard.changeCount
        let target = sourceApplication; let window = sourceWindow
        service.payload(id) { [weak self] result in
            guard let self, self.presentation == token, self.panel.isVisible, self.pasteGeneration.matches(action) else { return }
            self.choosing = false
            guard let payload = result else { self.panel.showMessage("记录无法读取，请重新复制原内容"); return }
            guard self.pasteboard.changeCount == clipboardCount else { self.panel.showMessage("剪贴板已更新，请重新选择"); return }
            if !paste {
                if self.write(payload) { self.lastAction = "copied"; self.closePanel(cancelPaste: true) }
                else { self.panel.showMessage("复制失败，请重试") }
                self.onChanged?(); return
            }
            guard self.allowsAutomaticPaste, self.keyboardAvailable, window != nil, let target, !target.isTerminated,
                  target.processIdentifier != ProcessInfo.processInfo.processIdentifier,
                  !ShortcutTransformer.isRemoteControl(bundleIdentifier: target.bundleIdentifier ?? "") else {
                self.panel.showMessage("原窗口不可用，可选择「仅复制」"); return
            }
            self.closePanel(cancelPaste: false); self.pendingTargetPID = target.processIdentifier
            target.activate(options: [.activateIgnoringOtherApps])
            self.focusQueue.async { [weak self] in
                guard let self, self.pasteGeneration.matches(action) else { return }
                if let window {
                    AXUIElementSetMessagingTimeout(window, 0.08)
                    guard self.pasteGeneration.matches(action) else { return }
                    AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
                    if self.pasteGeneration.matches(action) { AXUIElementPerformAction(window, kAXRaiseAction as CFString) }
                }
                DispatchQueue.main.async { [weak self] in
                    self?.waitToPaste(payload, target: target, window: window, clipboardCount: clipboardCount,
                                      token: action, deadline: Date().addingTimeInterval(1.5))
                }
            }
        }
    }
    private func waitToPaste(_ payload: (ClipboardEntry, Data), target: NSRunningApplication, window: AXUIElement?,
                             clipboardCount: Int, token: UInt64, deadline: Date) {
        guard pasteGeneration.matches(token), sessionActive, !keys.bypassed, isEnabled else { return }
        guard Date() < deadline, !target.isTerminated, pasteboard.changeCount == clipboardCount else {
            pendingTargetPID = nil; lastAction = "pasteCancelled"; onChanged?(); return
        }
        let flags = CGEventSource.flagsState(.combinedSessionState).intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift])
        guard flags.isEmpty, NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self] in
                self?.waitToPaste(payload, target: target, window: window, clipboardCount: clipboardCount, token: token, deadline: deadline)
            }; return
        }
        focusQueue.async { [weak self] in
            guard let self, self.pasteGeneration.matches(token) else { return }
            var correctWindow = window == nil
            if let window {
                let app = AXUIElementCreateApplication(target.processIdentifier); AXUIElementSetMessagingTimeout(app, 0.08)
                var focused: CFTypeRef?
                correctWindow = AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &focused) == .success
                    && focused.map { CFEqual($0, window) } == true
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pasteGeneration.matches(token) else { return }
                if !correctWindow {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
                        self?.waitToPaste(payload, target: target, window: window, clipboardCount: clipboardCount, token: token, deadline: deadline)
                    }; return
                }
                let currentFlags = CGEventSource.flagsState(.combinedSessionState).intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift])
                guard currentFlags.isEmpty, NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier,
                      self.pasteboard.changeCount == clipboardCount, self.keyboardAvailable else {
                    self.pendingTargetPID = nil; self.lastAction = "pasteCancelled"; self.onChanged?(); return
                }
                guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: true),
                      let up = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: false), self.write(payload) else {
                    self.pendingTargetPID = nil; self.lastAction = "pasteFailed"; self.onChanged?(); return
                }
                for event in [down, up] {
                    event.flags = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x8)
                    event.setIntegerValueField(.eventSourceUserData, value: Self.pasteEventTag)
                    event.post(tap: .cgSessionEventTap)
                }
                self.pendingTargetPID = nil; self.lastAction = "pasteSent"; self.onChanged?()
            }
        }
    }
    private func write(_ payload: (ClipboardEntry, Data)) -> Bool {
        let item = NSPasteboardItem()
        guard item.setData(payload.1, forType: NSPasteboard.PasteboardType(payload.0.kind.pasteboardType)),
              item.setString("", forType: NSPasteboard.PasteboardType(ClipboardCapturePolicy.ownType)) else { return false }
        pasteboard.clearContents()
        return pasteboard.writeObjects([item])
    }
    func clearHistory(keepingPinned: Bool) {
        let alert = NSAlert(); alert.messageText = keepingPinned ? "清空未置顶的剪贴板历史？" : "清空全部剪贴板历史？"
        alert.informativeText = keepingPinned ? "置顶记录和当前系统剪贴板会保留。" : "包括置顶记录；当前系统剪贴板会保留。"
        alert.addButton(withTitle: "清空"); alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn { service.clear(keepingPinned: keepingPinned) }
    }
    func configureShortcut() {
        dismiss(); onWillShow?()
        let previousApplication = NSWorkspace.shared.frontmostApplication
        NSApp.activate(ignoringOtherApps: true)
        defer {
            if let previousApplication, !previousApplication.isTerminated,
               previousApplication.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                previousApplication.activate(options: [.activateIgnoringOtherApps])
            }
        }
        let recorder = ClipboardShortcutRecorder(frame: NSRect(x: 0, y: 0, width: 290, height: 32)); recorder.hotKey = hotKey
        let alert = NSAlert(); alert.messageText = "剪贴板历史快捷键"
        alert.informativeText = "点击下方按钮后按组合键。请使用至少两个修饰键与一个字母、数字或符号键；包含 Command、Control 或 Option。\n\n默认：⌘⇧C，Windows 键盘通常是 Win+Shift+C。"
        alert.accessoryView = recorder
        alert.addButton(withTitle: "保存"); alert.addButton(withTitle: "取消"); alert.addButton(withTitle: "恢复默认")
        let result = alert.runModal()
        if result == .alertFirstButtonReturn { keys.hotKey = recorder.hotKey }
        else if result == .alertThirdButtonReturn { keys.hotKey = .standard }
        else { return }
        if let data = try? JSONEncoder().encode(keys.hotKey) { defaults.set(data, forKey: "clipboardHotKey") }
        onChanged?()
    }
}
