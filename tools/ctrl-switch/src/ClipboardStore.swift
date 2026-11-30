import Foundation
import CryptoKit

/// Confined to the clipboard worker queue. The index holds bounded previews, never image payloads.
final class ClipboardStore {
    enum Failure: Error { case invalidItem, capacity, corruptIndex, corruptPayload }
    private struct Index: Codable { var schema = 1; var entries: [ClipboardEntry] }
    let root: URL
    let limits: ClipboardLimits
    private(set) var entries: [ClipboardEntry] = []
    var totalBytes: Int { entries.reduce(0) { $0 + $1.bytes } }
    var ordered: [ClipboardEntry] {
        entries.sorted {
            if $0.pinned != $1.pinned { return $0.pinned }
            if $0.copiedAt != $1.copiedAt { return $0.copiedAt > $1.copiedAt }
            return $0.id < $1.id
        }
    }

    init(root: URL, limits: ClipboardLimits = ClipboardLimits()) throws {
        self.root = root; self.limits = limits
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        let index = root.appendingPathComponent("index.json")
        if fm.fileExists(atPath: index.path) {
            guard try regularSize(index) <= 2 * 1024 * 1024,
                  let saved = try? JSONDecoder().decode(Index.self, from: Data(contentsOf: index)),
                  // Schema 1 previously retained 200 records. Validate them all before reducing the limit.
                  saved.schema == 1, saved.entries.count <= max(200, limits.itemCount) else { throw Failure.corruptIndex }
            var seen = Set<String>()
            for entry in saved.entries {
                guard valid(entry), seen.insert(entry.id).inserted,
                      (try? regularSize(payloadURL(entry.id))) == entry.payloadBytes,
                      entry.thumbnailBytes == 0 || (try? regularSize(thumbnailURL(entry.id))) == entry.thumbnailBytes else {
                    throw Failure.corruptIndex
                }
            }
            entries = saved.entries
            guard totalBytes <= limits.totalBytes else { throw Failure.corruptIndex }
            let reduced = reducedToItemLimit(entries)
            if reduced.count != entries.count {
                try persist(reduced)
                entries = reduced
            }
        }
        // Only remove our UUID-named orphan files after a complete, valid index was loaded.
        let referenced = Set(entries.flatMap { [$0.id + ".payload", $0.id + ".thumbnail.png"] })
        for url in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            let name = url.lastPathComponent
            let stem = name.replacingOccurrences(of: ".thumbnail.png", with: "").replacingOccurrences(of: ".payload", with: "")
            if UUID(uuidString: stem) != nil, name == stem + ".payload" || name == stem + ".thumbnail.png",
               !referenced.contains(name) { try? fm.removeItem(at: url) }
        }
    }

    @discardableResult func insert(kind: ClipboardKind, data: Data, preview: String,
                                  thumbnail: Data? = nil, now: Date = Date()) throws -> ClipboardEntry {
        let thumb = thumbnail ?? Data()
        guard !data.isEmpty, data.count <= limits.itemBytes, thumb.count <= limits.thumbnailBytes,
              kind != .text || (data.count <= limits.textBytes && String(data: data, encoding: .utf8) != nil) else { throw Failure.invalidItem }
        let digest = Self.digest(kind: kind, data: data)
        if let existing = entries.firstIndex(where: { $0.digest == digest && $0.kind == kind }) {
            var next = entries; next[existing].copiedAt = now
            try persist(next); entries = next; return next[existing]
        }
        let entry = ClipboardEntry(id: UUID().uuidString, digest: digest, kind: kind,
            payloadBytes: data.count, thumbnailBytes: thumb.count, preview: String(preview.prefix(240)), copiedAt: now, pinned: false)
        var next = entries + [entry]
        let victims = entries.filter { !$0.pinned }.sorted { $0.copiedAt < $1.copiedAt }
        var cursor = 0
        while next.count > limits.itemCount || next.reduce(0, { $0 + $1.bytes }) > limits.totalBytes {
            guard cursor < victims.count else { throw Failure.capacity }
            next.removeAll { $0.id == victims[cursor].id }; cursor += 1
        }
        do {
            try writePrivate(data, to: payloadURL(entry.id))
            if !thumb.isEmpty { try writePrivate(thumb, to: thumbnailURL(entry.id)) }
            try persist(next)
        } catch {
            removeFiles(entry); throw error
        }
        let removed = entries.filter { old in !next.contains(where: { $0.id == old.id }) }
        entries = next; removed.forEach(removeFiles)
        return entry
    }

    func setPinned(_ id: String, _ pinned: Bool) throws {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        var next = entries; next[index].pinned = pinned
        next = reducedToItemLimit(next)
        try persist(next)
        let removed = entries.filter { old in !next.contains(where: { $0.id == old.id }) }
        entries = next; removed.forEach(removeFiles)
    }
    func remove(_ id: String) throws {
        guard let entry = entries.first(where: { $0.id == id }) else { return }
        let next = entries.filter { $0.id != id }; try persist(next); entries = next; removeFiles(entry)
    }
    func clear(keepingPinned: Bool) throws {
        let removed = entries.filter { !keepingPinned || !$0.pinned }
        let next = entries.filter { keepingPinned && $0.pinned }
        try persist(next); entries = next; removed.forEach(removeFiles)
    }
    func payload(_ id: String) throws -> (ClipboardEntry, Data)? {
        guard let entry = entries.first(where: { $0.id == id }) else { return nil }
        guard try regularSize(payloadURL(id)) == entry.payloadBytes else { throw Failure.corruptPayload }
        let data = try Data(contentsOf: payloadURL(id), options: .mappedIfSafe)
        guard Self.digest(kind: entry.kind, data: data) == entry.digest else { throw Failure.corruptPayload }
        return (entry, data)
    }
    func thumbnail(_ id: String) throws -> Data? {
        guard let entry = entries.first(where: { $0.id == id }), entry.thumbnailBytes > 0 else { return nil }
        guard try regularSize(thumbnailURL(id)) == entry.thumbnailBytes else { throw Failure.corruptPayload }
        return try Data(contentsOf: thumbnailURL(id))
    }
    func search(_ query: String, isCurrent: () -> Bool = { true }) -> [ClipboardEntry] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if needle.isEmpty { return ordered }
        var result: [ClipboardEntry] = []
        for entry in ordered {
            guard isCurrent() else { return [] }
            if entry.preview.localizedStandardContains(needle) { result.append(entry); continue }
            if entry.kind == .text, let (_, data) = try? payload(entry.id),
               let text = String(data: data, encoding: .utf8), text.localizedStandardContains(needle) { result.append(entry) }
        }
        return result
    }

    private func reducedToItemLimit(_ values: [ClipboardEntry]) -> [ClipboardEntry] {
        // A lower quota must not silently remove legacy pins. Unpinning makes them eligible again.
        let retainedCount = max(limits.itemCount, values.filter(\.pinned).count)
        guard values.count > retainedCount else { return values }
        let oldest = values.filter { !$0.pinned }.sorted {
            $0.copiedAt == $1.copiedAt ? $0.id < $1.id : $0.copiedAt < $1.copiedAt
        }
        let removed = Set(oldest.prefix(values.count - retainedCount).map(\.id))
        return values.filter { !removed.contains($0.id) }
    }
    private static func digest(kind: ClipboardKind, data: Data) -> String {
        var hash = SHA256(); hash.update(data: Data(kind.rawValue.utf8)); hash.update(data: data)
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    private func valid(_ entry: ClipboardEntry) -> Bool {
        UUID(uuidString: entry.id)?.uuidString == entry.id && entry.digest.count == 64
            && entry.digest.allSatisfy { "0123456789abcdef".contains($0) }
            && entry.payloadBytes > 0 && entry.payloadBytes <= limits.itemBytes
            && entry.thumbnailBytes >= 0 && entry.thumbnailBytes <= limits.thumbnailBytes
            && entry.preview.count <= 240 && (entry.kind != .text || entry.payloadBytes <= limits.textBytes)
    }
    private func payloadURL(_ id: String) -> URL { root.appendingPathComponent(id + ".payload") }
    private func thumbnailURL(_ id: String) -> URL { root.appendingPathComponent(id + ".thumbnail.png") }
    private func regularSize(_ url: URL) throws -> Int {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular, let size = attrs[.size] as? NSNumber else { throw Failure.corruptPayload }
        return size.intValue
    }
    private func writePrivate(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    private func persist(_ next: [ClipboardEntry]) throws {
        try writePrivate(JSONEncoder().encode(Index(entries: next)), to: root.appendingPathComponent("index.json"))
    }
    private func removeFiles(_ entry: ClipboardEntry) {
        try? FileManager.default.removeItem(at: payloadURL(entry.id))
        try? FileManager.default.removeItem(at: thumbnailURL(entry.id))
    }
}
