import AppKit
import ImageIO
import UniformTypeIdentifiers

/// All pasteboard reads, hashing, image decoding and persistence stay off the keyboard/UI thread.
final class ClipboardService {
    struct Snapshot {
        var count = 0
        var bytes = 0
        var captured = 0
        var skipped = 0
        var unavailable = false
    }
    var onChanged: ((Snapshot) -> Void)?
    private let queue = DispatchQueue(label: "local.ctrlswitch.clipboard", qos: .utility)
    private let recordingGeneration = ClipboardGeneration()
    private let queryGeneration = ClipboardGeneration()
    private let pasteboard: NSPasteboard
    private var store: ClipboardStore?
    private var timer: DispatchSourceTimer?
    private var recordingToken: UInt64 = 0
    private var recording = false
    private var lastChange = 0
    private var captured = 0
    private var skipped = 0

    init(root: URL, pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
        queue.async { [weak self] in
            guard let self else { return }
            self.store = try? ClipboardStore(root: root)
            self.emit()
        }
    }
    func configure(recording: Bool) {
        let token = recordingGeneration.advance()
        queue.async { [weak self] in
            guard let self, self.recordingGeneration.matches(token) else { return }
            self.timer?.cancel(); self.timer = nil
            self.recording = recording; self.recordingToken = token
            // Starting/resuming never imports copies made while recording was off.
            self.lastChange = self.pasteboard.changeCount
            guard recording, self.store != nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 0.5, repeating: 0.5, leeway: .milliseconds(120))
            timer.setEventHandler { [weak self] in self?.poll() }
            self.timer = timer; timer.resume()
        }
    }
    func stop() {
        recordingGeneration.advance(); queryGeneration.advance()
        queue.async { [weak self] in self?.timer?.cancel(); self?.timer = nil; self?.recording = false }
    }
    func search(_ query: String, completion: @escaping ([ClipboardEntry]) -> Void) {
        let token = queryGeneration.advance()
        queue.async { [weak self] in
            guard let self, self.queryGeneration.matches(token) else { return }
            let entries = self.store?.search(query, isCurrent: { self.queryGeneration.matches(token) }) ?? []
            DispatchQueue.main.async { [weak self] in
                guard self?.queryGeneration.matches(token) == true else { return }
                completion(entries)
            }
        }
    }
    func cancelSearch() { queryGeneration.advance() }
    func payload(_ id: String, completion: @escaping ((ClipboardEntry, Data)?) -> Void) {
        queue.async { [weak self] in
            let result = try? self?.store?.payload(id)
            DispatchQueue.main.async { completion(result ?? nil) }
        }
    }
    func previewText(_ id: String, completion: @escaping (String?) -> Void) {
        payload(id) { value in
            guard let (entry, data) = value, entry.kind == .text else { completion(nil); return }
            completion(String(data: data, encoding: .utf8).map { String($0.prefix(16_000)) })
        }
    }
    func thumbnail(_ id: String, completion: @escaping (CGImage?) -> Void) {
        queue.async { [weak self] in
            var image: CGImage?
            if let data = try? self?.store?.thumbnail(id),
               let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
               let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let width = props[kCGImagePropertyPixelWidth] as? Int,
               let height = props[kCGImagePropertyPixelHeight] as? Int, width <= 320, height <= 320 {
                image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
            }
            DispatchQueue.main.async { completion(image) }
        }
    }
    func setPinned(_ id: String, _ pinned: Bool) { mutate { try $0.setPinned(id, pinned) } }
    func remove(_ id: String) { mutate { try $0.remove(id) } }
    func clear(keepingPinned: Bool) { mutate { try $0.clear(keepingPinned: keepingPinned) } }
    private func mutate(_ body: @escaping (ClipboardStore) throws -> Void) {
        queue.async { [weak self] in
            guard let self, let store = self.store else { return }
            do { try body(store); self.emit() }
            catch { self.emit(unavailable: true) }
        }
    }
    private func emit(unavailable: Bool = false) {
        let snapshot = Snapshot(count: store?.entries.count ?? 0, bytes: store?.totalBytes ?? 0,
            captured: captured, skipped: skipped, unavailable: unavailable || store == nil)
        DispatchQueue.main.async { [weak self] in self?.onChanged?(snapshot) }
    }
    private func poll() {
        guard recording, recordingGeneration.matches(recordingToken), let store else { return }
        autoreleasepool {
            let count = pasteboard.changeCount
            guard count != lastChange else { return }
            lastChange = count
            // A denied read is not retried on every timer tick.
            if #available(macOS 15.4, *), pasteboard.accessBehavior == .alwaysDeny { return }
            let types = Set((pasteboard.types ?? []).map(\.rawValue))
            guard types.isDisjoint(with: ClipboardCapturePolicy.ignoredTypes), !types.contains("public.file-url"),
                  let items = pasteboard.pasteboardItems, items.count == 1,
                  let item = items.first,
                  let kind = ClipboardCapturePolicy.kind(types: Set(item.types.map(\.rawValue))) else { return }
            let data: Data
            var preview: String
            var thumbnail: Data?
            if kind == .text {
                guard let text = item.string(forType: .string), !text.isEmpty else { return }
                data = Data(text.utf8)
                guard data.count <= store.limits.textBytes else { skipped += 1; emit(); return }
                preview = String(text.prefix(800)).components(separatedBy: .whitespacesAndNewlines)
                    .filter { !$0.isEmpty }.joined(separator: " ")
                if preview.isEmpty { return }
            } else {
                guard let original = item.data(forType: NSPasteboard.PasteboardType(kind.pasteboardType)),
                      !original.isEmpty, original.count <= store.limits.itemBytes else { skipped += 1; emit(); return }
                data = original
                guard let result = Self.makeThumbnail(data) else { skipped += 1; emit(); return }
                preview = "图片 · \(result.width) × \(result.height)"
                thumbnail = result.data
            }
            guard recordingGeneration.matches(recordingToken), pasteboard.changeCount == count else { return }
            do {
                try store.insert(kind: kind, data: data, preview: preview, thumbnail: thumbnail)
                captured += 1; emit()
            } catch ClipboardStore.Failure.capacity { skipped += 1; emit() }
            catch ClipboardStore.Failure.invalidItem { skipped += 1; emit() }
            catch { emit(unavailable: true) }
        }
    }
    static func makeThumbnail(_ data: Data) -> (data: Data, width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 100_000, height <= 100_000, Double(width) * Double(height) <= 100_000_000,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 320,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return nil }
        let buffer = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(buffer, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination), buffer.length <= ClipboardLimits().thumbnailBytes else { return nil }
        return (buffer as Data, width, height)
    }
}
