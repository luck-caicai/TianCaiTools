import Foundation
import CoreGraphics

enum ClipboardTests {
    static func run(_ check: (Bool, String) -> Void) {
        inputTests(check)
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ctrl-switch-store-tests-" + UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        do {
            let store = try ClipboardStore(root: root)
            let text = String(repeating: "long prefix ", count: 40) + "NeedleBeyondPreview"
            let a = try store.insert(kind: .text, data: Data(text.utf8), preview: String(text.prefix(240)), now: Date(timeIntervalSince1970: 1))
            let b = try store.insert(kind: .png, data: Data([1, 2, 3, 4]), preview: "图片 · 20 × 30", thumbnail: Data([5, 6]), now: Date(timeIntervalSince1970: 2))
            try store.setPinned(a.id, true)
            let again = try store.insert(kind: .text, data: Data(text.utf8), preview: "ignored new title", now: Date(timeIntervalSince1970: 3))
            check(again.id == a.id && again.pinned && store.entries.count == 2, "duplicate promotes the same pinned item without multiplying history")
            check(store.ordered.first?.id == a.id, "pins stay above more recent ordinary records")
            check(store.search("needlebeyondpreview").map(\.id) == [a.id], "search reaches text beyond the bounded index preview")
            check(store.search("20 × 30").map(\.id) == [b.id], "image dimensions remain searchable without OCR")
            check(store.search("needle", isCurrent: { false }).isEmpty, "superseded search stops without delivering partial results")
            check(try store.payload(a.id)?.1 == Data(text.utf8), "text payload round trips exactly")
            check(try store.payload(b.id)?.1 == Data([1, 2, 3, 4]), "original image bytes round trip without thumbnail substitution")
            check(try store.thumbnail(b.id) == Data([5, 6]), "image thumbnail is a separate bounded file")
            let restored = try ClipboardStore(root: root)
            check(restored.entries == store.entries && restored.totalBytes == store.totalBytes, "restart restores pins, order, byte accounting and record identity")
            let attrs = try fm.attributesOfItem(atPath: root.path)
            check((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o700, "history directory is owner-only")
            let fileAttrs = try fm.attributesOfItem(atPath: root.appendingPathComponent(a.id + ".payload").path)
            check((fileAttrs[.posixPermissions] as? NSNumber)?.intValue == 0o600, "clipboard payload is owner-only")
            try store.clear(keepingPinned: true)
            check(store.entries.map(\.id) == [a.id] && !fm.fileExists(atPath: root.appendingPathComponent(b.id + ".payload").path), "ordinary clear retains pins and removes both image files")
            try store.clear(keepingPinned: false)
            check(store.entries.isEmpty && store.totalBytes == 0, "explicit full clear removes pinned records too")
            check(try ClipboardStore(root: root).entries.isEmpty, "clear persists across restart")

            var limits = ClipboardLimits(); limits.itemCount = 2; limits.totalBytes = 20; limits.itemBytes = 10; limits.textBytes = 10
            let quotaRoot = root.appendingPathComponent("quota")
            let quota = try ClipboardStore(root: quotaRoot, limits: limits)
            let q1 = try quota.insert(kind: .text, data: Data("abcdefghij".utf8), preview: "one", now: Date(timeIntervalSince1970: 1))
            try quota.setPinned(q1.id, true)
            let q2 = try quota.insert(kind: .text, data: Data("0123456789".utf8), preview: "two", now: Date(timeIntervalSince1970: 2))
            let q3 = try quota.insert(kind: .text, data: Data("ABCDEFGHIJ".utf8), preview: "three", now: Date(timeIntervalSince1970: 3))
            check(Set(quota.entries.map(\.id)) == [q1.id, q3.id], "quota evicts the oldest unpinned item and keeps pin identity")
            check(!fm.fileExists(atPath: quotaRoot.appendingPathComponent(q2.id + ".payload").path), "quota cleans evicted payloads after index commit")
            try quota.setPinned(q3.id, true)
            do { try quota.insert(kind: .text, data: Data("new".utf8), preview: "new"); check(false, "full pins must reject new capture") }
            catch ClipboardStore.Failure.capacity { check(quota.entries.count == 2 && quota.totalBytes == 20, "pin-only capacity rejects without deleting old items") }
            do { try quota.insert(kind: .text, data: Data(repeating: 1, count: 11), preview: "oversized"); check(false, "oversized capture must fail") }
            catch ClipboardStore.Failure.invalidItem { check(quota.entries.count == 2, "oversized capture cannot evict valid history") }

            try reducedLimitTests(check, root: root)

            let failureRoot = root.appendingPathComponent("failure")
            let failing = try ClipboardStore(root: failureRoot)
            let kept = try failing.insert(kind: .text, data: Data("keep".utf8), preview: "keep")
            let index = failureRoot.appendingPathComponent("index.json"), backup = failureRoot.appendingPathComponent("saved-index")
            try fm.moveItem(at: index, to: backup); try fm.createDirectory(at: index, withIntermediateDirectories: false)
            do { try failing.insert(kind: .text, data: Data("never commit".utf8), preview: "new"); check(false, "index failure must be reported") }
            catch { check(failing.entries.map(\.id) == [kept.id], "failed index write preserves the in-memory committed history") }
            check(try fm.contentsOfDirectory(atPath: failureRoot.path).filter { $0.hasSuffix(".payload") }.count == 1, "failed insert cleans its new payload")
            try fm.removeItem(at: index); try fm.moveItem(at: backup, to: index)
            check(try ClipboardStore(root: failureRoot).entries.map(\.id) == [kept.id], "failed insert preserves the restartable old index")
            let savedData = try Data(contentsOf: index)
            try Data("not JSON".utf8).write(to: index)
            do { _ = try ClipboardStore(root: failureRoot); check(false, "corrupt index must fail closed") }
            catch { check(fm.fileExists(atPath: failureRoot.appendingPathComponent(kept.id + ".payload").path), "corrupt index never triggers payload cleanup or history reset") }
            try savedData.write(to: index)
            var raw = try JSONSerialization.jsonObject(with: savedData) as! [String: Any]
            var rows = raw["entries"] as! [[String: Any]]; rows[0]["id"] = "../outside"; raw["entries"] = rows
            try JSONSerialization.data(withJSONObject: raw).write(to: index)
            do { _ = try ClipboardStore(root: failureRoot); check(false, "unsafe ID must not be read") }
            catch { check(fm.fileExists(atPath: failureRoot.appendingPathComponent(kept.id + ".payload").path), "unsafe IDs are rejected before file access/cleanup") }
            try savedData.write(to: index)
            try Data("fake".utf8).write(to: failureRoot.appendingPathComponent(kept.id + ".payload"))
            let corrupted = try ClipboardStore(root: failureRoot)
            do { _ = try corrupted.payload(kept.id); check(false, "same-size corrupt payload must not be pasted") }
            catch ClipboardStore.Failure.corruptPayload { check(true, "payload digest catches corruption before paste") }
        } catch {
            check(false, "clipboard persistence test failed: \(type(of: error))")
        }
    }
    private static func reducedLimitTests(_ check: (Bool, String) -> Void, root: URL) throws {
        let fm = FileManager.default, legacyRoot = root.appendingPathComponent("legacy-limit")
        var oldLimits = ClipboardLimits(); oldLimits.itemCount = 200
        let legacy = try ClipboardStore(root: legacyRoot, limits: oldLimits)
        var created: [ClipboardEntry] = []
        for index in 0..<61 {
            let value = try legacy.insert(kind: index == 0 ? .png : .text,
                data: Data("legacy-\(index)".utf8), preview: "legacy \(index)",
                thumbnail: index == 0 ? Data([1, 2, 3]) : nil, now: Date(timeIntervalSince1970: Double(index)))
            created.append(value)
        }
        try legacy.setPinned(created[1].id, true)
        try Data("unrelated".utf8).write(to: legacyRoot.appendingPathComponent("unrelated.txt"))
        let invalidRoot = root.appendingPathComponent("invalid-legacy-limit")
        try fm.copyItem(at: legacyRoot, to: invalidRoot)
        let invalidIndex = invalidRoot.appendingPathComponent("index.json")
        var bad = try JSONSerialization.jsonObject(with: Data(contentsOf: invalidIndex)) as! [String: Any]
        var rows = bad["entries"] as! [[String: Any]]; rows[60]["id"] = "../outside"; bad["entries"] = rows
        let invalidBytes = try JSONSerialization.data(withJSONObject: bad); try invalidBytes.write(to: invalidIndex)
        do { _ = try ClipboardStore(root: invalidRoot); check(false, "invalid legacy index must not be pruned") }
        catch {
            check(try Data(contentsOf: invalidIndex) == invalidBytes
                && fm.fileExists(atPath: invalidRoot.appendingPathComponent(created[0].id + ".payload").path),
                "legacy validation failure preserves index and eviction candidates")
        }

        let reduced = try ClipboardStore(root: legacyRoot)
        check(reduced.entries.count == 50, "old 61-record history migrates to the default 50-record quota")
        check(reduced.entries.contains { $0.id == created[1].id && $0.pinned }, "quota reduction retains the old pinned record")
        check(Set(reduced.entries.map(\.id)) == Set(created.suffix(49).map(\.id) + [created[1].id]),
            "quota reduction keeps exactly the newest eligible records plus pins")
        check(!fm.fileExists(atPath: legacyRoot.appendingPathComponent(created[0].id + ".payload").path)
            && !fm.fileExists(atPath: legacyRoot.appendingPathComponent(created[0].id + ".thumbnail.png").path),
            "migration removes evicted original and thumbnail files")
        check(fm.fileExists(atPath: legacyRoot.appendingPathComponent("unrelated.txt").path), "migration does not remove unrelated files")
        check(try ClipboardStore(root: legacyRoot).entries == reduced.entries, "reduced history persists across restart")
        let newest = try reduced.insert(kind: .text, data: Data("newest-record".utf8), preview: "newest", now: Date(timeIntervalSince1970: 100))
        check(reduced.entries.count == 50 && reduced.entries.contains { $0.id == newest.id }
            && !reduced.entries.contains { $0.id == created[12].id }, "record 51 replaces the oldest unpinned record")

        let pinsRoot = root.appendingPathComponent("legacy-pins")
        let oldPins = try ClipboardStore(root: pinsRoot, limits: oldLimits)
        for index in 0..<51 {
            let item = try oldPins.insert(kind: .text, data: Data("pin-\(index)".utf8), preview: "pin", now: Date(timeIntervalSince1970: Double(index)))
            try oldPins.setPinned(item.id, true)
        }
        let pins = try ClipboardStore(root: pinsRoot)
        check(pins.entries.count == 51 && pins.entries.allSatisfy(\.pinned), "legacy pins above the new quota are preserved")
        do { try pins.insert(kind: .text, data: Data("new".utf8), preview: "new"); check(false, "legacy full pins reject new capture") }
        catch ClipboardStore.Failure.capacity { check(pins.entries.count == 51, "full legacy pins do not grow or lose records") }
        let unpin = pins.entries[0].id, index = pinsRoot.appendingPathComponent("index.json"), backup = pinsRoot.appendingPathComponent("saved-index")
        try fm.moveItem(at: index, to: backup); try fm.createDirectory(at: index, withIntermediateDirectories: false)
        do { try pins.setPinned(unpin, false); check(false, "failed unpin migration must be reported") }
        catch {
            check(pins.entries.count == 51 && pins.entries.allSatisfy(\.pinned)
                && fm.fileExists(atPath: pinsRoot.appendingPathComponent(unpin + ".payload").path),
                "failed quota commit preserves pin state and payloads")
        }
        try fm.removeItem(at: index); try fm.moveItem(at: backup, to: index)
        try pins.setPinned(unpin, false)
        check(pins.entries.count == 50 && !fm.fileExists(atPath: pinsRoot.appendingPathComponent(unpin + ".payload").path),
            "unpinning legacy overflow converges to 50 and removes the eligible payload")
        check(try ClipboardStore(root: pinsRoot).entries.count == 50, "legacy pin convergence is durable")
    }
    private static func inputTests(_ check: (Bool, String) -> Void) {
        let stringType = ClipboardKind.text.pasteboardType
        check(ClipboardCapturePolicy.kind(types: [stringType]) == .text, "plain text is eligible")
        check(ClipboardCapturePolicy.kind(types: [stringType, "public.png", "public.tiff"]) == .png, "PNG has priority over duplicate image/text representations")
        check(ClipboardCapturePolicy.kind(types: ["public.tiff"]) == .tiff, "TIFF screenshots remain eligible")
        for kind: ClipboardKind in [.jpeg, .heic, .heif, .gif] {
            check(ClipboardCapturePolicy.kind(types: [kind.pasteboardType]) == kind, "common original image representations remain eligible")
        }
        check(ClipboardCapturePolicy.kind(types: ["public.file-url", "public.png"]) == nil, "file references cannot masquerade as retained image data")
        for type in ClipboardCapturePolicy.ignoredTypes {
            check(ClipboardCapturePolicy.kind(types: [stringType, "public.png", type]) == nil, "confidential, temporary and self-written copies are excluded")
        }
        check(ClipboardHotKey.standard.isValid && ClipboardHotKey.standard.title == "⇧⌘C", "default is Maccy's Command+Shift+C")
        check(!ClipboardHotKey(keyCode: 9, modifiers: CGEventFlags.maskCommand.rawValue).isValid, "ordinary Command+V cannot become the history shortcut")
        check(!ClipboardHotKey(keyCode: 8, modifiers: CGEventFlags.maskControl.rawValue).isValid, "ordinary Ctrl+C cannot become the history shortcut")
        for code: CGKeyCode in 0...127 {
            for flags: CGEventFlags in [[], .maskControl, .maskCommand, .maskAlternate, .maskShift,
                [.maskCommand, .maskShift], [.maskCommand, .maskShift, .maskAlphaShift],
                [.maskCommand, .maskShift, .maskAlternate], [.maskCommand, .maskShift, .maskSecondaryFn]] {
                var state = ClipboardShortcutState(); state.enabled = true
                let expected = code == 8 && flags.intersection(ClipboardHotKey.modifierMask).rawValue == ClipboardHotKey.standard.modifiers
                let result = state.handle(.keyDown, key: code, flags: flags)
                check(result.consume == expected && result.toggle == expected, "only the configured exact combination opens history")
                check(state.handle(.keyUp, key: code, flags: []).consume == expected, "only a consumed shortcut down owns its matching release")
            }
        }
        var state = ClipboardShortcutState(); state.enabled = true
        let flags: CGEventFlags = [.maskCommand, .maskShift]
        check(!state.handle(.keyDown, key: 8, flags: flags, isRepeat: true).consume, "a remote-held repeat cannot open a fresh local panel")
        check(state.handle(.keyDown, key: 8, flags: flags).toggle, "fresh shortcut opens history")
        state.bypassed = true; state.enabled = false
        check(state.handle(.keyDown, key: 8, flags: [], isRepeat: true).consume, "consumed down drains repeats across remote/disable transition")
        check(state.handle(.keyUp, key: 8, flags: []).consume && state.held.isEmpty, "remote transition drains the old local release")
        check(!state.handle(.keyDown, key: 8, flags: flags).consume, "new remote shortcut is untouched")
        state.reset(); check(state.bypassed && !state.enabled, "reset preserves policy and user setting")
        state.enabled = true; state.bypassed = false
        _ = state.handle(.keyDown, key: 8, flags: flags)
        state.hotKey = ClipboardHotKey(keyCode: 9, modifiers: CGEventFlags([.maskControl, .maskAlternate]).rawValue)
        check(state.handle(.keyUp, key: 8, flags: []).consume, "changing shortcut mid-hold keeps the old release paired")
        check(!state.handle(.keyDown, key: 8, flags: flags).consume, "old shortcut is restored to the app")
        check(state.handle(.keyDown, key: 9, flags: [.maskControl, .maskAlternate]).toggle, "custom shortcut works independently of Win Ctrl")
        let generation = ClipboardGeneration(); let token = generation.current()
        generation.advance(); check(!generation.matches(token), "pause/close immediately invalidates in-flight work")
    }
}
