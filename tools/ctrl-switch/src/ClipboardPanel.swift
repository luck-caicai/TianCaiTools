import AppKit

private final class ClipboardWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class ClipboardTable: NSTableView {
    var onPointerRow: ((Int) -> Void)?
    private var tracking: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area); tracking = area
    }
    override func mouseMoved(with event: NSEvent) {
        onPointerRow?(row(at: convert(event.locationInWindow, from: nil)))
    }
}

private final class ClipboardCell: NSTableCellView {
    var itemID = ""
    let thumbnail = NSImageView()
    let titleLabel = NSTextField(wrappingLabelWithString: "")
    let detailLabel = NSTextField(labelWithString: "")
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        thumbnail.imageScaling = .scaleProportionallyUpOrDown
        thumbnail.wantsLayer = true; thumbnail.layer?.cornerRadius = 6; thumbnail.layer?.masksToBounds = true
        titleLabel.font = .systemFont(ofSize: 13); titleLabel.maximumNumberOfLines = 2
        titleLabel.lineBreakMode = .byTruncatingTail
        detailLabel.font = .systemFont(ofSize: 10); detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingTail
        for view in [thumbnail, titleLabel, detailLabel] { view.translatesAutoresizingMaskIntoConstraints = false; addSubview(view) }
        NSLayoutConstraint.activate([
            thumbnail.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            thumbnail.centerYAnchor.constraint(equalTo: centerYAnchor),
            thumbnail.widthAnchor.constraint(equalToConstant: 52), thumbnail.heightAnchor.constraint(equalToConstant: 52),
            titleLabel.leadingAnchor.constraint(equalTo: thumbnail.trailingAnchor, constant: 10),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 9),
            detailLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            detailLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            detailLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -9)
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// A fresh non-activating, key-capable panel for every presentation. No image survives hide().
final class ClipboardPanel: NSObject, ClipboardPanelPresenting, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate, NSWindowDelegate {
    var onSearch: ((String) -> Void)?
    var onChoose: ((String, Bool) -> Void)?
    var onPin: ((String, Bool) -> Void)?
    var onDelete: ((String) -> Void)?
    var onClear: (() -> Void)?
    var onPause: (() -> Void)?
    var onDismiss: (() -> Void)?
    var requestImage: ((String, @escaping (CGImage?) -> Void) -> Void)?
    var requestText: ((String, @escaping (String?) -> Void) -> Void)?
    private var window: ClipboardWindow?
    private var table: ClipboardTable?
    private var search: NSSearchField?
    private var imagePreview: NSImageView?
    private var textPreview: NSTextView?
    private var textScroll: NSScrollView?
    private var emptyLabel: NSTextField?
    private var statusLabel: NSTextField?
    private var hintLabel: NSTextField?
    private var pinButton: NSButton?
    private var deleteButton: NSButton?
    private var pasteButton: NSButton?
    private var copyButton: NSButton?
    private var pauseButton: NSButton?
    private var monitor: Any?
    private var rows: [ClipboardEntry] = []
    private var generation: UInt64 = 0
    private var pointerBaseline = NSEvent.mouseLocation
    private var canPaste = false
    private var closing = false
    private let dates: DateFormatter = { let f = DateFormatter(); f.dateStyle = .short; f.timeStyle = .short; return f }()
    var isVisible: Bool { window?.isVisible == true }
    var query: String { search?.stringValue ?? "" }
    var isReadyForPaste: Bool { true }
    var uiProcessIDs: [pid_t] { [] }
    var readyLatencyMilliseconds: Double { 0 }
    func ownsProcess(_ pid: pid_t) -> Bool { false }
    func confirmClear(keepingPinned: Bool, completion: @escaping (Bool) -> Void) {
        completion(ClipboardDialogs.confirmClear(keepingPinned: keepingPinned))
    }
    func recordShortcut(_ current: ClipboardHotKey, completion: @escaping (ClipboardHotKey?) -> Void) {
        completion(ClipboardDialogs.recordShortcut(current))
    }
    var selectedID: String? { selected?.id }
    private var selected: ClipboardEntry? {
        guard let row = table?.selectedRow, rows.indices.contains(row) else { return nil }; return rows[row]
    }

    func show(hotKey: String, canPaste: Bool) {
        hide(); generation &+= 1; closing = false; self.canPaste = canPaste
        let panel = ClipboardWindow(contentRect: NSRect(x: 0, y: 0, width: 710, height: 520),
            styleMask: [.titled, .closable, .fullSizeContentView, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "剪贴板历史"; panel.titleVisibility = .hidden; panel.titlebarAppearsTransparent = true
        panel.isFloatingPanel = true; panel.level = .floating; panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false; panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.acceptsMouseMovedEvents = true; panel.delegate = self
        let root = NSVisualEffectView()
        root.material = .hudWindow; root.blendingMode = .behindWindow; root.state = .active
        panel.contentView = root
        let title = NSTextField(labelWithString: "剪贴板历史")
        title.font = .systemFont(ofSize: 17, weight: .semibold)
        let shortcut = NSTextField(labelWithString: hotKey)
        shortcut.font = .monospacedSystemFont(ofSize: 12, weight: .medium); shortcut.textColor = .secondaryLabelColor
        let search = NSSearchField(); search.placeholderString = "搜索文字记录"; search.delegate = self
        search.sendsSearchStringImmediately = true; search.setAccessibilityLabel("搜索剪贴板历史")
        let table = ClipboardTable()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("history")); column.width = 334
        table.addTableColumn(column); table.headerView = nil; table.rowHeight = 76; table.intercellSpacing = NSSize(width: 0, height: 2)
        table.dataSource = self; table.delegate = self; table.backgroundColor = .clear
        table.selectionHighlightStyle = .regular; table.allowsEmptySelection = false
        table.target = self; table.action = #selector(chooseRow)
        table.setAccessibilityLabel("剪贴板记录")
        table.onPointerRow = { [weak self] row in
            guard let self, self.rows.indices.contains(row), NSEvent.mouseLocation != self.pointerBaseline else { return }
            self.pointerBaseline = NSEvent.mouseLocation
            self.table?.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        let list = NSScrollView(); list.documentView = table; list.hasVerticalScroller = true
        list.drawsBackground = false; list.scrollerStyle = .overlay
        let empty = NSTextField(wrappingLabelWithString: "还没有记录\n复制文字或图片后会出现在这里")
        empty.alignment = .center; empty.textColor = .secondaryLabelColor; empty.font = .systemFont(ofSize: 13)
        let divider = NSBox(); divider.boxType = .separator
        let preview = NSImageView(); preview.imageScaling = .scaleProportionallyUpOrDown
        preview.setAccessibilityLabel("图片预览")
        let text = NSTextView(); text.isEditable = false; text.isSelectable = true; text.drawsBackground = false
        text.identifier = NSUserInterfaceItemIdentifier("clipboard-text-preview"); text.setAccessibilityLabel("文字预览")
        text.font = .systemFont(ofSize: 13); text.textColor = .labelColor; text.textContainerInset = NSSize(width: 8, height: 8)
        let textScroll = NSScrollView(); textScroll.documentView = text; textScroll.hasVerticalScroller = true; textScroll.drawsBackground = false
        text.isVerticallyResizable = true; text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]; text.textContainer?.widthTracksTextView = true
        let status = NSTextField(labelWithString: "正在读取历史…"); status.font = .systemFont(ofSize: 11); status.textColor = .secondaryLabelColor
        let hint = NSTextField(labelWithString: "↑↓ 选择 · 单击 / Enter \(canPaste ? "粘贴" : "复制") · Esc 收起")
        hint.font = .systemFont(ofSize: 10); hint.textColor = .secondaryLabelColor
        let pause = NSButton(title: "暂停记录", target: self, action: #selector(pauseClicked))
        let clear = NSButton(title: "清空未置顶…", target: self, action: #selector(clearClicked))
        let pin = NSButton(title: "置顶", target: self, action: #selector(pinClicked))
        let delete = NSButton(title: "删除", target: self, action: #selector(deleteClicked))
        let copy = NSButton(title: "仅复制", target: self, action: #selector(copyClicked))
        let paste = NSButton(title: canPaste ? "粘贴" : "复制", target: self, action: #selector(pasteClicked))
        paste.bezelStyle = .rounded
        for view in [title, shortcut, search, list, empty, divider, preview, textScroll, status, hint, pause, clear, pin, delete, copy, paste] {
            view.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20), title.topAnchor.constraint(equalTo: root.topAnchor, constant: 32),
            shortcut.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20), shortcut.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            search.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16), search.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            search.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 13), search.heightAnchor.constraint(equalToConstant: 28),
            list.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8), list.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 12),
            list.widthAnchor.constraint(equalToConstant: 350), list.bottomAnchor.constraint(equalTo: status.topAnchor, constant: -12),
            empty.centerXAnchor.constraint(equalTo: list.centerXAnchor), empty.centerYAnchor.constraint(equalTo: list.centerYAnchor),
            empty.widthAnchor.constraint(equalToConstant: 280),
            divider.leadingAnchor.constraint(equalTo: list.trailingAnchor, constant: 6), divider.widthAnchor.constraint(equalToConstant: 1),
            divider.topAnchor.constraint(equalTo: list.topAnchor), divider.bottomAnchor.constraint(equalTo: list.bottomAnchor),
            preview.leadingAnchor.constraint(equalTo: divider.trailingAnchor, constant: 16), preview.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            preview.topAnchor.constraint(equalTo: list.topAnchor), preview.bottomAnchor.constraint(equalTo: pin.topAnchor, constant: -14),
            textScroll.leadingAnchor.constraint(equalTo: preview.leadingAnchor), textScroll.trailingAnchor.constraint(equalTo: preview.trailingAnchor),
            textScroll.topAnchor.constraint(equalTo: preview.topAnchor), textScroll.bottomAnchor.constraint(equalTo: preview.bottomAnchor),
            pin.leadingAnchor.constraint(equalTo: preview.leadingAnchor), pin.bottomAnchor.constraint(equalTo: list.bottomAnchor),
            delete.leadingAnchor.constraint(equalTo: pin.trailingAnchor, constant: 8), delete.centerYAnchor.constraint(equalTo: pin.centerYAnchor),
            copy.trailingAnchor.constraint(equalTo: paste.leadingAnchor, constant: -8), copy.centerYAnchor.constraint(equalTo: paste.centerYAnchor),
            paste.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16), paste.centerYAnchor.constraint(equalTo: pin.centerYAnchor),
            status.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18), status.bottomAnchor.constraint(equalTo: hint.topAnchor, constant: -9),
            status.trailingAnchor.constraint(lessThanOrEqualTo: pause.leadingAnchor, constant: -8),
            pause.trailingAnchor.constraint(equalTo: clear.leadingAnchor, constant: -8), pause.centerYAnchor.constraint(equalTo: status.centerYAnchor),
            clear.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16), clear.centerYAnchor.constraint(equalTo: status.centerYAnchor),
            hint.leadingAnchor.constraint(equalTo: status.leadingAnchor), hint.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14)
        ])
        self.window = panel; self.table = table; self.search = search; self.imagePreview = preview
        self.textPreview = text; self.textScroll = textScroll; self.emptyLabel = empty
        self.statusLabel = status; self.hintLabel = hint; self.pinButton = pin; self.deleteButton = delete
        self.pasteButton = paste; self.copyButton = copy; self.pauseButton = pause
        copy.isHidden = !canPaste
        pointerBaseline = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }) ?? NSScreen.main
        if let frame = screen?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.midY - panel.frame.height / 2))
        } else { panel.center() }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            return self.handleKey(event) ? nil : event
        }
        panel.makeKeyAndOrderFront(nil); panel.makeFirstResponder(search)
        setEntries([])
    }

    func hide() {
        closing = true; generation &+= 1
        if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil
        window?.delegate = nil; window?.orderOut(nil); window?.close(); window = nil
        table = nil; search = nil; imagePreview = nil; textPreview = nil; textScroll = nil; emptyLabel = nil
        statusLabel = nil; hintLabel = nil; pinButton = nil; deleteButton = nil; pasteButton = nil; copyButton = nil; pauseButton = nil
        rows.removeAll()
    }
    func setEntries(_ entries: [ClipboardEntry]) {
        let previous = selectedID
        rows = entries; table?.reloadData()
        emptyLabel?.isHidden = !entries.isEmpty
        emptyLabel?.stringValue = query.isEmpty ? "还没有记录\n复制文字或图片后会出现在这里" : "没有匹配的记录"
        if !entries.isEmpty {
            let row = previous.flatMap { id in entries.firstIndex(where: { $0.id == id }) } ?? 0
            table?.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        updateSelection()
    }
    func updateStatus(_ snapshot: ClipboardSnapshot, paused: Bool) {
        if snapshot.unavailable { statusLabel?.stringValue = "历史暂时不可用，请退出后重试" }
        else {
            statusLabel?.stringValue = "\(snapshot.count) 条 · \(ByteCountFormatter.string(fromByteCount: Int64(snapshot.bytes), countStyle: .file)) · \(paused ? "已暂停" : "本机保存")"
                + (snapshot.skipped > 0 ? " · \(snapshot.skipped) 次未收录" : "")
            statusLabel?.toolTip = snapshot.skipped > 0 ? "部分内容因大小、格式或历史容量限制而未收录；置顶记录不会自动淘汰。" : nil
        }
        pauseButton?.title = paused ? "继续记录" : "暂停记录"
    }
    func showMessage(_ text: String) { hintLabel?.stringValue = text }
    func windowShouldClose(_ sender: NSWindow) -> Bool { onDismiss?(); return false }
    func windowDidResignKey(_ notification: Notification) { if !closing { onDismiss?() } }
    func controlTextDidChange(_ obj: Notification) {
        if query.count > 4096 { search?.stringValue = String(query.prefix(4096)) }
        pointerBaseline = NSEvent.mouseLocation; onSearch?(query)
    }
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableViewSelectionDidChange(_ notification: Notification) { updateSelection() }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        let cell = (tableView.makeView(withIdentifier: NSUserInterfaceItemIdentifier("clipboard-cell"), owner: self) as? ClipboardCell) ?? ClipboardCell()
        cell.identifier = NSUserInterfaceItemIdentifier("clipboard-cell")
        let entry = rows[row]; cell.itemID = entry.id
        cell.titleLabel.stringValue = (entry.pinned ? "📌 " : "") + entry.preview
        cell.detailLabel.stringValue = "\(entry.kind.isImage ? "图片" : "文字") · \(dates.string(from: entry.copiedAt))"
        cell.thumbnail.image = NSImage(systemSymbolName: entry.kind.isImage ? "photo" : "doc.text", accessibilityDescription: entry.kind.isImage ? "图片" : "文字")
        if entry.kind.isImage {
            let token = generation
            requestImage?(entry.id) { [weak self, weak cell] image in
                guard let self, self.generation == token, cell?.itemID == entry.id, let image else { return }
                cell?.thumbnail.image = NSImage(cgImage: image, size: .zero)
            }
        }
        return cell
    }
    private func updateSelection() {
        let entry = selected
        for button in [pinButton, deleteButton, pasteButton, copyButton] { button?.isEnabled = entry != nil }
        pinButton?.title = entry?.pinned == true ? "取消置顶" : "置顶"
        imagePreview?.image = nil; textPreview?.string = ""
        imagePreview?.isHidden = entry?.kind.isImage != true; textScroll?.isHidden = entry?.kind != .text
        guard let entry else { return }
        let token = generation
        if entry.kind.isImage {
            requestImage?(entry.id) { [weak self] image in
                guard let self, self.generation == token, self.selectedID == entry.id, let image else { return }
                self.imagePreview?.image = NSImage(cgImage: image, size: .zero)
            }
        } else {
            requestText?(entry.id) { [weak self] text in
                guard let self, self.generation == token, self.selectedID == entry.id else { return }
                self.textPreview?.string = text ?? "记录暂时无法读取"
            }
        }
    }
    private func handleKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if event.keyCode == 53 { onDismiss?(); return true }
        if flags.isEmpty, event.keyCode == 125 || event.keyCode == 126 {
            guard !rows.isEmpty else { return true }
            pointerBaseline = NSEvent.mouseLocation
            let row = min(max(0, (table?.selectedRow ?? 0) + (event.keyCode == 125 ? 1 : -1)), rows.count - 1)
            table?.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false); table?.scrollRowToVisible(row); return true
        }
        if event.keyCode == 36 || event.keyCode == 76 {
            if flags.isEmpty { choose(paste: canPaste); return true }
            if flags == .option { choose(paste: false); return true }
        }
        if flags == .option, event.keyCode == 35 { pinClicked(); return true }
        if flags == .option, event.keyCode == 51 { deleteClicked(); return true }
        return false
    }
    private func choose(paste: Bool) { if let id = selectedID { onChoose?(id, paste) } }
    @objc private func chooseRow() { choose(paste: canPaste) }
    @objc private func pasteClicked() { choose(paste: canPaste) }
    @objc private func copyClicked() { choose(paste: false) }
    @objc private func pinClicked() { if let entry = selected { onPin?(entry.id, !entry.pinned) } }
    @objc private func deleteClicked() { if let id = selectedID { onDelete?(id) } }
    @objc private func clearClicked() { onClear?() }
    @objc private func pauseClicked() { onPause?() }
}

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

enum ClipboardDialogs {
    static func confirmClear(keepingPinned: Bool) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert(); alert.messageText = keepingPinned ? "清空未置顶的剪贴板历史？" : "清空全部剪贴板历史？"
        alert.informativeText = keepingPinned ? "置顶记录和当前系统剪贴板会保留。" : "包括置顶记录；当前系统剪贴板会保留。"
        alert.addButton(withTitle: "清空"); alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }
    static func recordShortcut(_ current: ClipboardHotKey) -> ClipboardHotKey? {
        NSApp.activate(ignoringOtherApps: true)
        let recorder = ClipboardShortcutRecorder(frame: NSRect(x: 0, y: 0, width: 290, height: 32)); recorder.hotKey = current
        let alert = NSAlert(); alert.messageText = "剪贴板历史快捷键"
        alert.informativeText = "点击下方按钮后按组合键。请使用至少两个修饰键与一个字母、数字或符号键；包含 Command、Control 或 Option。\n\n默认：⌘⇧C，Windows 键盘通常是 Win+Shift+C。"
        alert.accessoryView = recorder
        alert.addButton(withTitle: "保存"); alert.addButton(withTitle: "取消"); alert.addButton(withTitle: "恢复默认")
        let result = alert.runModal()
        if result == .alertFirstButtonReturn { return recorder.hotKey }
        if result == .alertThirdButtonReturn { return .standard }
        return nil
    }
}
