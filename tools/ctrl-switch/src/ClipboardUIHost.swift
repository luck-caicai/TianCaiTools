import AppKit
import ImageIO

/// Owns only UI: no clipboard capture, history store, global keyboard tap or privileged AX calls.
final class ClipboardUIHost {
    let panel = ClipboardPanel()
    private var channel: ClipboardUIChannel!
    private var nextRequest: UInt64 = 0
    private var active = true
    private var images: [UInt64: (CGImage?) -> Void] = [:]
    private var texts: [UInt64: (String?) -> Void] = [:]

    init() {
        channel = ClipboardUIChannel(input: .standardInput, output: .standardOutput,
            onMessage: { [weak self] message in self?.receive(message) },
            onClosed: { [weak self] in self?.active = false; self?.panel.hide(); NSApp.terminate(nil) })
        panel.onSearch = { [weak self] text in self?.send(ClipboardUIMessage(kind: "query", text: text)) }
        panel.onChoose = { [weak self] id, paste in self?.send(ClipboardUIMessage(kind: "choose", id: id, flag: paste)) }
        panel.onPin = { [weak self] id, pinned in self?.send(ClipboardUIMessage(kind: "pin", id: id, flag: pinned)) }
        panel.onDelete = { [weak self] id in self?.send(ClipboardUIMessage(kind: "delete", id: id)) }
        panel.onClear = { [weak self] in self?.send(ClipboardUIMessage(kind: "clear")) }
        panel.onPause = { [weak self] in self?.send(ClipboardUIMessage(kind: "pause")) }
        panel.onDismiss = { [weak self] in self?.send(ClipboardUIMessage(kind: "dismiss")) }
        panel.requestImage = { [weak self] id, completion in
            guard let self, self.images.count < 256 else { completion(nil); return }
            self.nextRequest &+= 1; let request = self.nextRequest
            self.images[request] = completion
            self.send(ClipboardUIMessage(kind: "imageRequest", request: request, id: id))
        }
        panel.requestText = { [weak self] id, completion in
            guard let self, self.texts.count < 64 else { completion(nil); return }
            self.nextRequest &+= 1; let request = self.nextRequest
            self.texts[request] = completion
            self.send(ClipboardUIMessage(kind: "textRequest", request: request, id: id))
        }
    }
    private func send(_ message: ClipboardUIMessage) { channel.send(message) }
    private func receive(_ message: ClipboardUIMessage) {
        switch message.kind {
        case "show":
            panel.show(hotKey: String((message.text ?? "").prefix(64)), canPaste: message.flag == true)
            send(ClipboardUIMessage(kind: "ready"))
        case "entries":
            guard let entries = message.entries, entries.count <= 200,
                  entries.allSatisfy({ UUID(uuidString: $0.id) != nil && $0.preview.count <= 240 }) else { return }
            panel.setEntries(entries)
        case "status":
            if let snapshot = message.snapshot { panel.updateStatus(snapshot, paused: message.flag == true) }
        case "message": panel.showMessage(String((message.text ?? "").prefix(512)))
        case "image":
            guard let request = message.request, let completion = images.removeValue(forKey: request) else { return }
            completion(message.image.flatMap(Self.decodeThumbnail))
        case "text":
            if let request = message.request { texts.removeValue(forKey: request)?(message.text.map { String($0.prefix(16_000)) }) }
        case "confirmClear":
            outsideDispatchCallback { [weak self] in
                guard let self else { return }
                let answer = ClipboardDialogs.confirmClear(keepingPinned: message.flag == true)
                self.send(ClipboardUIMessage(kind: "clearResult", flag: answer))
            }
        case "recordShortcut":
            guard let key = message.hotKey, key.isValid else { return }
            outsideDispatchCallback { [weak self] in
                guard let self else { return }
                self.send(ClipboardUIMessage(kind: "shortcutResult", hotKey: ClipboardDialogs.recordShortcut(key)))
            }
        default: break
        }
    }
    private func outsideDispatchCallback(_ action: @escaping () -> Void) {
        // AppKit's modal loop must not hold a main dispatch block: EOF/cancel still need to run.
        let timer = Timer(timeInterval: 0.001, repeats: false) { [weak self] _ in
            guard self?.active == true else { return }; action()
        }
        RunLoop.main.add(timer, forMode: .common)
    }
    private static func decodeThumbnail(_ data: Data) -> CGImage? {
        guard data.count <= 192 * 1024,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 320, height <= 320 else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }
}
