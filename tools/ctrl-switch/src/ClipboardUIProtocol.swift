import AppKit
import Darwin

protocol ClipboardPanelPresenting: AnyObject {
    var onSearch: ((String) -> Void)? { get set }
    var onChoose: ((String, Bool) -> Void)? { get set }
    var onPin: ((String, Bool) -> Void)? { get set }
    var onDelete: ((String) -> Void)? { get set }
    var onClear: (() -> Void)? { get set }
    var onPause: (() -> Void)? { get set }
    var onDismiss: (() -> Void)? { get set }
    var requestImage: ((String, @escaping (CGImage?) -> Void) -> Void)? { get set }
    var requestText: ((String, @escaping (String?) -> Void) -> Void)? { get set }
    var isVisible: Bool { get }
    var query: String { get }
    var isReadyForPaste: Bool { get }
    var uiProcessIDs: [pid_t] { get }
    var readyLatencyMilliseconds: Double { get }
    func ownsProcess(_ pid: pid_t) -> Bool
    func show(hotKey: String, canPaste: Bool)
    func hide()
    func setEntries(_ entries: [ClipboardEntry])
    func updateStatus(_ snapshot: ClipboardSnapshot, paused: Bool)
    func showMessage(_ text: String)
    func confirmClear(keepingPinned: Bool, completion: @escaping (Bool) -> Void)
    func recordShortcut(_ current: ClipboardHotKey, completion: @escaping (ClipboardHotKey?) -> Void)
}

/// Private anonymous pipes only. Original clipboard payloads are never sent to the UI.
struct ClipboardUIMessage: Codable {
    var kind: String
    var request: UInt64?
    var id: String?
    var flag: Bool?
    var text: String?
    var entries: [ClipboardEntry]?
    var snapshot: ClipboardSnapshot?
    var hotKey: ClipboardHotKey?
    var image: Data?
}

/// Bounded newline-delimited JSON. IO and parsing never block the keyboard/main thread.
final class ClipboardUIChannel {
    private static let maximumFrame = 1024 * 1024
    private let input: FileHandle
    private let output: FileHandle
    private let reading = DispatchQueue(label: "local.ctrlswitch.clipboard.ui-input", qos: .userInitiated)
    private let writing = DispatchQueue(label: "local.ctrlswitch.clipboard.ui-output", qos: .userInitiated)
    private var source: DispatchSourceRead?
    private let lock = NSLock()
    private var buffer = Data()
    private var closed = false
    private let onMessage: (ClipboardUIMessage) -> Void
    private let onClosed: () -> Void

    init(input: FileHandle, output: FileHandle, onMessage: @escaping (ClipboardUIMessage) -> Void,
         onClosed: @escaping () -> Void) {
        self.input = input; self.output = output; self.onMessage = onMessage; self.onClosed = onClosed
        _ = fcntl(output.fileDescriptor, F_SETNOSIGPIPE, 1)
        let descriptor = input.fileDescriptor
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: reading)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            guard self.isOpen else { return }
            var bytes = [UInt8](repeating: 0, count: 65_536)
            let count = Darwin.read(descriptor, &bytes, bytes.count)
            if count > 0 { self.receive(Data(bytes.prefix(count))) }
            else if count == 0 || (errno != EINTR && errno != EAGAIN) { self.close() }
        }
        // Close only after all read handlers have finished, so the fd cannot be reused under a read.
        source.setCancelHandler { try? input.close() }
        self.source = source; source.resume()
    }
    private func receive(_ bytes: Data) {
        autoreleasepool {
            lock.lock()
            guard !closed else { lock.unlock(); return }
            buffer.append(bytes)
            var messages: [ClipboardUIMessage] = []
            var invalid = false
            while let end = buffer.firstIndex(of: 10) {
                let frame = Data(buffer[..<end]); buffer.removeSubrange(...end)
                guard frame.count <= Self.maximumFrame,
                      let message = try? JSONDecoder().decode(ClipboardUIMessage.self, from: frame) else { invalid = true; break }
                messages.append(message)
            }
            if buffer.count > Self.maximumFrame { invalid = true }
            lock.unlock()
            if invalid { close(); return }
            for message in messages {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isOpen else { return }; self.onMessage(message)
                }
            }
        }
    }
    private var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return !closed }
    func send(_ message: ClipboardUIMessage) {
        writing.async { [weak self] in
            guard let self, self.isOpen,
                  var data = try? JSONEncoder().encode(message), data.count <= Self.maximumFrame else { return }
            data.append(10)
            do { try self.output.write(contentsOf: data) } catch { self.close() }
        }
    }
    func close() {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        closed = true; buffer.removeAll(); lock.unlock()
        source?.cancel()
        writing.async { [output] in try? output.close() }
        DispatchQueue.main.async { [onClosed] in onClosed() }
    }
    deinit { source?.cancel(); writing.async { [output] in try? output.close() } }
}
