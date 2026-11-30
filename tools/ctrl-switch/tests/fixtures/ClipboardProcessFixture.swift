// Local desktop integration. Only synthetic history and a uniquely named pasteboard.
import AppKit
import ImageIO
import Darwin

@main struct ClipboardProcessFixture {
    static var checks: [String: Bool] = [:]
    static var controller: ClipboardController!
    static var ui: ClipboardUIProcess!
    static var board: NSPasteboard!
    static var root: URL!
    static var output: URL!
    static var suite = ""
    static var png = Data()
    static let text = String(repeating: "独立界面进程合成文字。", count: 50) + "NeedleAtTheEnd"
    static var reports: [String: [String: Any]] = [:]
    static var baseline: UInt64 = 0
    static var latencies: [Double] = []
    static var initialEntries: [ClipboardEntry] = []
    static var eofProcess: Process?
    static var eofChannel: ClipboardUIChannel?
    static var host: ClipboardUIHost?
    static func after(_ delay: Double, _ action: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: action) }
    static func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
    static var content: NSView? { NSApp.windows.first(where: { $0.isVisible && $0.title == "剪贴板历史" })?.contentView }
    static var table: NSTableView? { content.flatMap { views($0).compactMap { $0 as? NSTableView }.first } }
    static func footprint() -> UInt64 {
        var value = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &value) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? value.phys_footprint : 0
    }
    static func wait(_ label: String, until condition: @escaping () -> Bool, then: @escaping () -> Void) {
        let deadline = Date().addingTimeInterval(8)
        func poll() {
            if condition() { checks[label] = true; then() }
            else if Date() < deadline { after(0.05, poll) }
            else { checks[label] = false; finish() }
        }
        poll()
    }
    static func reportURL(_ mode: String) -> URL { root.appendingPathComponent("ui-" + mode + ".json") }
    static func readReport(_ mode: String) -> Bool {
        guard let data = try? Data(contentsOf: reportURL(mode)),
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        reports[mode] = value; return true
    }
    static func prepare(_ mode: String) { ui.childArguments = ["--ui", mode, reportURL(mode).path] }
    static func main() {
        if CommandLine.arguments.count >= 4, CommandLine.arguments[1] == "--ui" {
            child(mode: CommandLine.arguments[2], report: URL(fileURLWithPath: CommandLine.arguments[3])); return
        }
        let app = NSApplication.shared; app.setActivationPolicy(.accessory)
        output = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "clipboard-process-fixture.json")
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrl-switch-process-fixture-" + UUID().uuidString)
        suite = "local.ctrlswitch.process-fixture." + UUID().uuidString
        board = NSPasteboard.withUniqueName()
        do {
            let store = try ClipboardStore(root: root)
            let c = CGContext(data: nil, width: 640, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            c.setFillColor(CGColor(red: 0.1, green: 0.7, blue: 0.8, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: 640, height: 400))
            let buffer = NSMutableData()
            let encoder = CGImageDestinationCreateWithData(buffer, "public.png" as CFString, 1, nil)!
            CGImageDestinationAddImage(encoder, c.makeImage()!, nil)
            guard CGImageDestinationFinalize(encoder), let thumb = ClipboardService.makeThumbnail(buffer as Data) else { exit(2) }
            png = buffer as Data
            let picture = try store.insert(kind: .png, data: png, preview: "合成图片 · 640 × 400", thumbnail: thumb.data)
            try store.setPinned(picture.id, true)
            _ = try store.insert(kind: .text, data: Data(text.utf8), preview: "合成文字正文")
            initialEntries = store.ordered
        } catch { fputs("Cannot prepare isolated process fixture\n", stderr); exit(2) }
        ui = ClipboardUIProcess(executableURL: Bundle.main.executableURL!)
        controller = ClipboardController(defaults: UserDefaults(suiteName: suite)!, enabled: true,
            root: root, pasteboard: board, allowsAutomaticPaste: false, presenter: ui)
        after(0.7) {
            baseline = footprint(); prepare("text"); controller.togglePanel()
            wait("textCopiedAcrossProcess", until: {
                readReport("text") && !controller.panel.isVisible && ui.uiProcessIDs.isEmpty && board.string(forType: .string) == text
            }) { imagePhase() }
        }
        app.run()
    }
    static func imagePhase() {
        checks["fullTextSearchAndPreview"] = reports["text"]?["preview"] as? Bool == true
        checks["textCloseReleasesParentCache"] = controller.cacheBytes == 0 && ui.isReadyForPaste
        latencies.append(ui.readyLatencyMilliseconds)
        prepare("image"); controller.togglePanel()
        wait("originalPNGCopiedAcrossProcess", until: {
            readReport("image") && !ui.isVisible && ui.uiProcessIDs.isEmpty && board.data(forType: .png) == png
        }) {
            checks["copyDoesNotReenterHistory"] = controller.snapshot.count == 2 && controller.snapshot.captured == 0
            checks["imagePreviewDelivered"] = reports["image"]?["preview"] as? Bool == true
            latencies.append(ui.readyLatencyMilliseconds)
            prepare("cancel"); controller.togglePanel()
            wait("localEscapeClosesChild", until: { readReport("cancel") && !ui.isVisible && ui.uiProcessIDs.isEmpty }) { remotePhase() }
        }
    }
    static func remotePhase() {
        prepare("hold-remote"); controller.togglePanel()
        wait("remoteFixtureReady", until: { readReport("hold-remote") && ui.isVisible }) {
            controller.setInputBypassed(true)
            wait("remoteBypassReapsChild", until: { ui.uiProcessIDs.isEmpty && !ui.isVisible }) {
                controller.togglePanel(); checks["remoteCannotReopenUI"] = !ui.isVisible
                controller.setInputBypassed(false); crashPhase()
            }
        }
    }
    static func crashPhase() {
        prepare("crash"); controller.togglePanel()
        wait("unexpectedExitCancelsPresentation", until: { readReport("crash") && !ui.isVisible && ui.uiProcessIDs.isEmpty }) {
            board.clearContents(); board.setString("synthetic copy after child crash", forType: .string)
            wait("captureSurvivesUIExit", until: { controller.snapshot.count == 3 }) {
                prepare("malformed"); controller.togglePanel()
                wait("oversizedFrameClosesOnlyChild", until: { !ui.isVisible && ui.uiProcessIDs.isEmpty }) { rapidPhase() }
            }
        }
    }
    static func rapidPhase() {
        prepare("hold-rapid")
        controller.togglePanel(); controller.dismiss(); controller.togglePanel(); controller.dismiss()
        wait("dismissDuringLaunchLeavesNoChild", until: { ui.uiProcessIDs.isEmpty && ui.isReadyForPaste }) { cycle(0) }
    }
    static func cycle(_ index: Int) {
        if index == 3 { shortcutPhase(); return }
        let mode = "hold-cycle-\(index)"; prepare(mode); controller.togglePanel()
        wait("cycle\(index)Ready", until: { readReport(mode) && ui.isVisible }) {
            controller.dismiss()
            wait("cycle\(index)Reaped", until: { ui.uiProcessIDs.isEmpty && ui.isReadyForPaste }) { cycle(index + 1) }
        }
    }
    static func shortcutPhase() {
        prepare("shortcut"); controller.setKeyboardAvailable(true); controller.configureShortcut()
        wait("shortcutDialogInChild", until: { readReport("shortcut") && !ui.uiProcessIDs.isEmpty }) {
            let key = CGEvent(keyboardEventSource: nil, virtualKey: 8, keyDown: true)!
            key.flags = [.maskCommand, .maskShift]
            checks["recorderDoesNotSwallowRecordedHotkey"] = !controller.handle(type: .keyDown, event: key)
            wait("shortcutDialogReaped", until: { ui.uiProcessIDs.isEmpty }) {
                controller.setKeyboardAvailable(false)
                checks["shortcutSavedInResident"] = controller.hotKey == .standard
                clearPhase(confirmed: false)
            }
        }
    }
    static func clearPhase(confirmed: Bool) {
        let mode = confirmed ? "clear-confirm" : "clear-cancel", before = board.changeCount
        prepare(mode); controller.clearHistory(keepingPinned: true)
        wait(mode, until: { readReport(mode) && ui.uiProcessIDs.isEmpty && controller.snapshot.count == (confirmed ? 1 : 3) }) {
            checks[mode + "PreservesPasteboard"] = board.changeCount == before
            if confirmed { eofPhase() } else { clearPhase(confirmed: true) }
        }
    }
    static func eofPhase(modal: Bool = false) {
        let mode = modal ? "dialog-eof" : "hold-eof", prefix = modal ? "modalEOF" : "parentEOF"
        let child = Process(), to = Pipe(), from = Pipe()
        child.executableURL = Bundle.main.executableURL
        child.arguments = ["--ui", mode, reportURL(mode).path]
        child.standardInput = to.fileHandleForReading; child.standardOutput = from.fileHandleForWriting
        child.standardError = FileHandle.nullDevice
        do { try child.run() } catch { checks[prefix + "Starts"] = false; finish(); return }
        try? to.fileHandleForReading.close(); try? from.fileHandleForWriting.close()
        eofProcess = child
        eofChannel = ClipboardUIChannel(input: from.fileHandleForReading, output: to.fileHandleForWriting,
            onMessage: { _ in }, onClosed: {})
        if modal { eofChannel?.send(ClipboardUIMessage(kind: "confirmClear", flag: true)) }
        else {
            eofChannel?.send(ClipboardUIMessage(kind: "show", flag: false, text: "fixture"))
            eofChannel?.send(ClipboardUIMessage(kind: "entries", entries: initialEntries))
        }
        wait(prefix + "Starts", until: { readReport(mode) }) {
            eofChannel?.close(); eofChannel = nil
            wait(prefix + "ExitsWithoutTerminationSignal", until: { !child.isRunning }) {
                if modal { finish() } else { eofPhase(modal: true) }
            }
        }
    }
    static func finish() {
        controller?.stop(); eofChannel?.close()
        if let eofProcess, eofProcess.isRunning { eofProcess.terminate() }
        after(0.6) {
            checks["allUIProcessesReaped"] = ui?.uiProcessIDs.isEmpty == true
            checks["parentCacheReleased"] = controller?.cacheBytes == 0
            let finalMemory = footprint()
            checks["graphicsCacheStaysOutOfResident"] = finalMemory < baseline + 64 * 1024 * 1024
            let pids = Set(reports.values.compactMap { ($0["pid"] as? NSNumber)?.int32Value } + [getpid()])
            let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
            checks["noParentOrChildWindowRemains"] = !windows.contains { row in
                (row[kCGWindowOwnerPID as String] as? NSNumber).map { pids.contains($0.int32Value) } == true
            }
            let result: [String: Any] = ["passed": checks.values.allSatisfy { $0 }, "checks": checks,
                "parentFootprintBefore": baseline, "parentFootprintAfter": finalMemory,
                "readyLatencyMilliseconds": latencies, "children": reports,
                "scope": "synthetic data and unique pasteboard; UI/paste bridge, no global input or automatic paste"]
            try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]).write(to: output)
            board?.releaseGlobally(); UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            if let root { try? FileManager.default.removeItem(at: root) }
            print("Clipboard process integration: \(checks.values.filter { $0 }.count)/\(checks.count)")
            if checks.values.contains(false) { print(checks.filter { !$0.value }.keys.sorted()) }
            exit(checks.values.allSatisfy { $0 } ? 0 : 1)
        }
    }
    static func child(mode: String, report: URL) {
        if mode == "malformed" {
            _ = fcntl(STDOUT_FILENO, F_SETNOSIGPIPE, 1)
            try? FileHandle.standardOutput.write(contentsOf: Data(repeating: 65, count: 1024 * 1024 + 2)); return
        }
        let app = NSApplication.shared; app.setActivationPolicy(.accessory); host = ClipboardUIHost()
        func save(_ preview: Bool) {
            let value: [String: Any] = ["pid": getpid(), "preview": preview, "footprintBytes": footprint()]
            try? JSONSerialization.data(withJSONObject: value).write(to: report)
        }
        func button(_ title: String) -> NSButton? {
            let root = NSApp.modalWindow?.contentView ?? content
            return root.flatMap { views($0).compactMap { $0 as? NSButton }.first { $0.title == title } }
        }
        let deadline = Date().addingTimeInterval(7)
        func poll() {
            if mode == "shortcut" || mode.hasPrefix("clear-") || mode == "dialog-eof" {
                let title = mode == "shortcut" ? "恢复默认" : (mode == "clear-cancel" || mode == "dialog-eof" ? "取消" : "清空")
                if let button = button(title) {
                    save(true)
                    if mode != "dialog-eof" { after(0.4) { button.performClick(nil) } }
                    return
                }
            } else if let view = content, (table?.numberOfRows ?? 0) > 0 {
                if mode == "crash" { save(true); exit(37) }
                if mode.hasPrefix("hold-") { save(true); return }
                if mode == "text", let search = views(view).compactMap({ $0 as? NSSearchField }).first, search.stringValue.isEmpty {
                    search.stringValue = "NeedleAtTheEnd"
                    host?.panel.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
                }
                let preview = mode == "text"
                    ? views(view).compactMap { $0 as? NSTextView }.contains { $0.identifier?.rawValue == "clipboard-text-preview" && $0.string.contains("NeedleAtTheEnd") }
                    : views(view).compactMap { $0 as? NSImageView }.contains { $0.frame.width > 200 && $0.image != nil }
                if preview {
                    if let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) { view.cacheDisplay(in: view.bounds, to: bitmap) }
                    after(2) {
                        save(true)
                        if mode == "cancel", let window = NSApp.keyWindow,
                           let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                               windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) {
                            NSApp.postEvent(key, atStart: false)
                        } else { button("复制")?.performClick(nil) }
                    }
                    return
                }
            }
            if Date() < deadline { after(0.05, poll) } else { save(false); exit(3) }
        }
        after(0.1, poll); app.run()
    }
}
