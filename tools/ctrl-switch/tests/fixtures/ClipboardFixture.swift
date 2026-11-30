// Local integration fixture. Uses a unique pasteboard and a temporary history directory.
// Never posts global input or sends a paste to another application.
import AppKit
import ApplicationServices
import ImageIO
import Darwin

@main struct ClipboardFixture {
    static var checks: [String: Bool] = [:]
    static var controller: ClipboardController!
    static var privateBoard: NSPasteboard!
    static var output: URL!
    static var root: URL!
    static var suite = ""
    static var originalChange = 0
    static var rawPNG = Data()
    static var rawTIFF = Data()
    static var seedCount = 0
    static var memorySamples: [String: UInt64] = [:]
    static func after(_ seconds: Double, _ body: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: body) }
    static func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
    static var content: NSView? { NSApp.windows.first(where: { $0.isVisible && $0.title == "剪贴板历史" })?.contentView }
    static var table: NSTableView? { content.flatMap { views($0).compactMap { $0 as? NSTableView }.first } }
    static func click(_ title: String) -> Bool {
        guard let root = content, let button = views(root).compactMap({ $0 as? NSButton }).first(where: { $0.title == title }), button.isEnabled,
              let action = button.action else { return false }
        return NSApp.sendAction(action, to: button.target, from: button)
    }
    static func write(_ text: String, marker: String? = nil) {
        let item = NSPasteboardItem(); item.setString(text, forType: .string)
        if let marker { item.setString("", forType: NSPasteboard.PasteboardType(marker)) }
        privateBoard.clearContents(); privateBoard.writeObjects([item])
    }
    static func main() {
        if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--prepare-stress" {
            prepareStress(URL(fileURLWithPath: CommandLine.arguments[2])); return
        }
        if CommandLine.arguments.count >= 4, CommandLine.arguments[1] == "--stress" {
            runStress(root: URL(fileURLWithPath: CommandLine.arguments[2]), output: URL(fileURLWithPath: CommandLine.arguments[3])); return
        }
        let app = NSApplication.shared; app.setActivationPolicy(.accessory)
        output = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "clipboard-fixture.json")
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrl-switch-clipboard-fixture-" + UUID().uuidString)
        suite = "local.ctrlswitch.clipboard-fixture." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        privateBoard = NSPasteboard.withUniqueName(); originalChange = NSPasteboard.general.changeCount
        do {
            let store = try ClipboardStore(root: root)
            _ = try store.insert(kind: .text, data: Data("项目备忘：今天把文字与图片历史接入菜单栏。".utf8), preview: "项目备忘：文字与图片历史", now: Date(timeIntervalSinceNow: -60))
            let longText = String(repeating: "这是一段合成测试内容。", count: 40) + "NeedleAtTheEnd"
            _ = try store.insert(kind: .text, data: Data(longText.utf8), preview: "长文字测试 · 支持搜索正文", now: Date(timeIntervalSinceNow: -120))
            _ = try store.insert(kind: .text, data: Data("终端：Ctrl+C 中断；Command+C / V 复制粘贴。".utf8), preview: "终端快捷键备忘", now: Date(timeIntervalSinceNow: -180))
            let image = NSImage(size: NSSize(width: 640, height: 400)); image.lockFocus()
            NSColor(calibratedRed: 0.09, green: 0.15, blue: 0.27, alpha: 1).setFill()
            NSBezierPath(rect: NSRect(x: 0, y: 0, width: 640, height: 400)).fill()
            NSColor.systemTeal.setFill(); NSBezierPath(roundedRect: NSRect(x: 42, y: 56, width: 556, height: 288), xRadius: 22, yRadius: 22).fill()
            ("图片剪贴板" as NSString).draw(at: NSPoint(x: 88, y: 212), withAttributes: [.font: NSFont.systemFont(ofSize: 44, weight: .semibold), .foregroundColor: NSColor.white])
            ("合成图片 · 640 × 400" as NSString).draw(at: NSPoint(x: 92, y: 160), withAttributes: [.font: NSFont.systemFont(ofSize: 23), .foregroundColor: NSColor.white])
            image.unlockFocus(); rawTIFF = image.tiffRepresentation!
            var frame = NSRect(x: 0, y: 0, width: 640, height: 400)
            let bitmap = image.cgImage(forProposedRect: &frame, context: nil, hints: nil)!
            rawPNG = NSBitmapImageRep(cgImage: bitmap).representation(using: .png, properties: [:])!
            let thumbnail = ClipboardService.makeThumbnail(rawPNG)!
            let picture = try store.insert(kind: .png, data: rawPNG, preview: "图片 · 640 × 400", thumbnail: thumbnail.data)
            try store.setPinned(picture.id, true)
            seedCount = store.entries.count
        } catch { fputs("Cannot prepare synthetic clipboard fixture\n", stderr); exit(1) }
        controller = ClipboardController(defaults: defaults, enabled: true, root: root, pasteboard: privateBoard, allowsAutomaticPaste: false)
        after(0.7) {
            controller.togglePanel()
            after(0.5) { initialPanel() }
        }
        app.run()
    }
    static func initialPanel() {
        memorySamples["mixedPanelOpen"] = footprint()
        checks["loadedPersistentRecords"] = controller.snapshot.count == seedCount
        checks["panelHasAllRows"] = table?.numberOfRows == seedCount && controller.panel.isVisible
        checks["imagePreviewDecodedWithinBudget"] = controller.cacheBytes > 0 && controller.cacheBytes <= 4 * 1024 * 1024
        if let view = content, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try? bitmap.representation(using: .png, properties: [:])?.write(to: output.deletingLastPathComponent().appendingPathComponent("clipboard-fixture.png"))
        }
        checks["copyButtonWired"] = click("复制")
        after(0.7) {
            checks["imageCopyRetainsOriginalBytes"] = privateBoard.data(forType: .png) == rawPNG
            checks["copyDoesNotFeedBackIntoHistory"] = controller.snapshot.count == seedCount && controller.snapshot.captured == 0
            checks["copyDismissesAndReleasesImages"] = !controller.panel.isVisible && controller.cacheBytes == 0
            controller.togglePanel()
            after(0.35) {
                if let root = content, let search = views(root).compactMap({ $0 as? NSSearchField }).first {
                    search.stringValue = "needleattheend"
                    (controller.panel as? ClipboardPanel)?.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
                }
                after(0.4) {
                    checks["searchFindsTextBeyondPreview"] = table?.numberOfRows == 1
                    if let root = content {
                        let text = views(root).compactMap { $0 as? NSTextView }.first { $0.identifier?.rawValue == "clipboard-text-preview" }
                        checks["textPreviewIsVisible"] = text?.string.contains("NeedleAtTheEnd") == true && (text?.frame.height ?? 0) > 0
                        if let bitmap = root.bitmapImageRepForCachingDisplay(in: root.bounds) {
                            root.cacheDisplay(in: root.bounds, to: bitmap)
                            try? bitmap.representation(using: .png, properties: [:])?.write(to: output.deletingLastPathComponent().appendingPathComponent("clipboard-fixture-text.png"))
                        }
                    }
                    let before = privateBoard.changeCount
                    checks["editingCopyActionWired"] = click("复制")
                    if let root = content, let field = views(root).compactMap({ $0 as? NSSearchField }).first {
                        field.stringValue = ""; (controller.panel as? ClipboardPanel)?.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
                    }
                    after(0.3) {
                        checks["editingSearchCancelsPendingCopy"] = privateBoard.changeCount == before && controller.panel.isVisible
                        checks["cancelledCopyActionWired"] = click("复制")
                        controller.dismiss()
                        after(0.3) {
                            checks["staleCopyCannotOverwriteClipboard"] = privateBoard.changeCount == before && !controller.panel.isVisible
                            write("recorded synthetic text")
                            after(0.75) { capturedText() }
                        }
                    }
                }
            }
        }
    }
    static func capturedText() {
        checks["newCopyCaptured"] = controller.snapshot.count == seedCount + 1 && controller.snapshot.captured == 1
        write("concealed synthetic content", marker: "org.nspasteboard.ConcealedType")
        after(0.75) {
            checks["concealedCopyIgnored"] = controller.snapshot.count == seedCount + 1
            controller.togglePaused()
            after(0.1) {
                write("copied while paused")
                after(0.75) {
                    checks["pauseStopsCapture"] = controller.snapshot.count == seedCount + 1
                    controller.togglePaused()
                    after(0.1) {
                        checks["resumeDoesNotImportPausedCopy"] = controller.snapshot.count == seedCount + 1
                        write("fresh copy after resume")
                        after(0.75) { capturedResume() }
                    }
                }
            }
        }
    }
    static func capturedResume() {
        checks["resumeCapturesOnlyNewCopy"] = controller.snapshot.count == seedCount + 2
        let item = NSPasteboardItem(); item.setData(rawTIFF, forType: .tiff)
        privateBoard.clearContents(); privateBoard.writeObjects([item])
        after(0.75) {
            checks["tiffImageCaptureWorks"] = controller.snapshot.count == seedCount + 3
            controller.setSessionActive(false)
            after(0.1) {
                write("session suspended synthetic copy")
                after(0.75) {
                    checks["sessionSuspensionStopsCapture"] = controller.snapshot.count == seedCount + 3
                    controller.setSessionActive(true)
                    controller.setInputBypassed(true); controller.togglePanel()
                    checks["remoteBypassCannotOpenPanel"] = !controller.panel.isVisible
                    controller.setInputBypassed(false); controller.togglePanel()
                    after(0.3) {
                        checks["localPanelReturnsAfterRemote"] = controller.panel.isVisible
                        controller.setEnabled(false)
                        after(0.1) {
                            write("feature disabled synthetic copy")
                            after(0.75) {
                                checks["disableStopsCaptureAndDismisses"] = controller.snapshot.count == seedCount + 3 && !controller.panel.isVisible
                                finish()
                            }
                        }
                    }
                }
            }
        }
    }
    static func finish() {
        controller.stop()
        after(0.2) {
            checks["testPasteboardIsDistinct"] = privateBoard.name != NSPasteboard.general.name
            checks["noVisibleFixtureWindowsRemain"] = NSApp.windows.allSatisfy { !$0.isVisible }
            let ownWindows = (CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? [])
                .filter { ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == getpid() }
            checks["noWindowServerSurfaceRemains"] = ownWindows.isEmpty
            let success = checks.values.allSatisfy { $0 }
            memorySamples["mixedPanelClosed"] = footprint()
            let report: [String: Any] = ["passed": success, "checks": checks,
                "physicalFootprintBytes": memorySamples,
                "generalClipboardCounterChangedDuringTest": NSPasteboard.general.changeCount != originalChange,
                "scope": "isolated pasteboard, synthetic images/text, production store/service/panel; no global input or automatic paste"]
            if let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys, .prettyPrinted]) { try? data.write(to: output) }
            privateBoard.releaseGlobally()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
            print("Clipboard native integration: \(checks.values.filter { $0 }.count)/\(checks.count)")
            if !success { print(checks.filter { !$0.value }.keys.sorted()) }
            exit(success ? 0 : 1)
        }
    }
    static func footprint() -> UInt64 {
        var memory = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &memory) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? memory.phys_footprint : 0
    }
    static func prepareStress(_ root: URL) {
        guard root.lastPathComponent.hasPrefix("clipboard-stress-") else { exit(2) }
        do {
            let store = try ClipboardStore(root: root)
            for index in 0..<ClipboardLimits().itemCount {
                try autoreleasepool {
                    let context = CGContext(data: nil, width: 1600, height: 1000, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                    for stripe in 0..<20 {
                        let value = CGFloat((index * 17 + stripe * 31) % 256) / 255
                        context.setFillColor(CGColor(red: value, green: CGFloat(stripe) / 20, blue: CGFloat(index) / 200, alpha: 1))
                        context.fill(CGRect(x: stripe * 80, y: 0, width: 80, height: 1000))
                    }
                    let image = context.makeImage()!, data = NSMutableData()
                    let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)!
                    CGImageDestinationAddImage(destination, image, nil)
                    guard CGImageDestinationFinalize(destination), let thumb = ClipboardService.makeThumbnail(data as Data) else { throw ClipboardStore.Failure.invalidItem }
                    try store.insert(kind: .png, data: data as Data, preview: "合成图片 \(index + 1) · 1600 × 1000", thumbnail: thumb.data,
                        now: Date(timeIntervalSince1970: Double(index)))
                }
            }
            print("Prepared \(store.entries.count) synthetic images, \(store.totalBytes) bytes")
        } catch { fputs("Cannot prepare stress fixture\n", stderr); exit(1) }
    }
    static func runStress(root: URL, output: URL) {
        guard root.lastPathComponent.hasPrefix("clipboard-stress-") else { exit(2) }
        let app = NSApplication.shared; app.setActivationPolicy(.accessory)
        let suite = "local.ctrlswitch.clipboard-stress." + UUID().uuidString
        let board = NSPasteboard.withUniqueName(), before = footprint(), generalCount = NSPasteboard.general.changeCount
        let controller = ClipboardController(defaults: UserDefaults(suiteName: suite)!, enabled: true,
            root: root, pasteboard: board, allowsAutomaticPaste: false)
        var samples: [String: UInt64] = ["beforeController": before]
        after(0.8) {
            samples["loadedHistory"] = footprint(); controller.togglePanel()
            after(0.8) {
                samples["panelOpen"] = footprint()
                let decoded = controller.cacheBytes, count = controller.snapshot.count, bytes = controller.snapshot.bytes
                controller.dismiss()
                after(1.2) {
                    samples["panelClosed"] = footprint()
                    let passed = count == ClipboardLimits().itemCount && decoded > 0 && decoded <= 4 * 1024 * 1024
                        && controller.cacheBytes == 0 && !controller.panel.isVisible && board.name != NSPasteboard.general.name
                    let report: [String: Any] = ["passed": passed, "imageCount": count, "diskBytes": bytes,
                        "sourceImagePixels": [1600, 1000], "decodedCacheWhileOpen": decoded,
                        "decodedCacheAfterClose": controller.cacheBytes, "physicalFootprintBytes": samples,
                        "generalClipboardCounterChangedDuringTest": NSPasteboard.general.changeCount != generalCount,
                        "scope": "fresh isolated native fixture process; not an estimate of incremental memory in the resident app"]
                    if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) { try? data.write(to: output) }
                    controller.stop(); board.releaseGlobally()
                    UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
                    try? FileManager.default.removeItem(at: root)
                    print(String(data: (try? JSONSerialization.data(withJSONObject: report)) ?? Data(), encoding: .utf8) ?? "")
                    exit(passed ? 0 : 1)
                }
            }
        }
        app.run()
    }
}
