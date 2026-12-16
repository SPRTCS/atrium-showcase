// What: How every AI or agent write in Atrium becomes a changeset that can be
//       reviewed as a diff and rolled back later.
// Why:  The vault is plain Markdown the user owns. Models and agents may change
//       it, but never silently and never in a way that cannot be undone. A
//       rollback must also never destroy edits the user made afterwards.
// Excerpt, trimmed for reading. Comments translated from German.

// MARK: - Recording a change

/// Collects before/after for each file touched while one AI result or agent
/// call is applied, then stores it as a changeset in `.atrium/changesets`.
@MainActor
final class ChangesetBuilder {
    private let vault: VaultManager
    private var snapshots: [String: FileSnapshot] = [:]
    let captureId: UUID?

    func write(_ text: String, to url: URL) throws {
        let rel = vault.relPath(of: url)
        if snapshots[rel] == nil {
            snapshots[rel] = FileSnapshot(relPath: rel, before: vault.read(url), after: nil)
        }
        try vault.write(text, to: url)
        snapshots[rel]?.after = text
    }

    @discardableResult
    func commit(summary: String, context: ModelContext) throws -> ChangeSetRecord? {
        guard !snapshots.isEmpty else { return nil }
        // Store only the changed lines, not both full versions of the file.
        let changeset = ChangesetFile(id: UUID(), captureId: captureId, createdAt: .now, summary: summary,
                                      files: snapshots.values.map(ChangesetCodec.compact))
        let data = try ChangesetCodec.encode(changeset)
        let fileURL = vault.changesetsDir.appendingPathComponent("\(changeset.id.uuidString.lowercased()).json")
        try vault.write(String(decoding: data, as: UTF8.self), to: fileURL)
        // ... insert the derived index record and append one line to the audit log
    }
}

// MARK: - Compact patches with a guard hash

enum ChangesetCodec {
    static func compact(relPath: String, before: String?, after: String?) -> FileSnapshot {
        var snapshot = FileSnapshot(relPath: relPath, before: nil, after: nil)
        snapshot.patch = makePatch(before: before, after: after)   // line diff
        snapshot.existedBefore = before != nil
        snapshot.existsAfter = after != nil
        snapshot.afterHash = after.map(hash)                        // SHA-256
        return snapshot
    }

    /// Rebuilds the version before the change from the file as it is now.
    /// Only allowed if the file is still exactly what the change wrote.
    static func restoredBefore(_ snapshot: FileSnapshot, current: String?) throws -> String? {
        guard let patch = snapshot.patch else { return snapshot.before }
        guard snapshot.truncated != true else { throw RestoreError.notRevertible(snapshot.relPath) }
        let existsAfter = snapshot.existsAfter ?? true
        guard (current != nil) == existsAfter else { throw RestoreError.changed(snapshot.relPath) }
        if let current {
            guard let expected = snapshot.afterHash, hash(current) == expected else {
                throw RestoreError.changed(snapshot.relPath)
            }
        }
        var changes: [CollectionDifference<String>.Change] = []
        for edit in patch.removed { changes.append(.remove(offset: edit.o, element: edit.l, associatedWith: nil)) }
        for edit in patch.inserted { changes.append(.insert(offset: edit.o, element: edit.l, associatedWith: nil)) }
        guard let difference = CollectionDifference(changes),
              let restored = lines(current).applying(difference.inverse()) else {
            throw RestoreError.invalid(snapshot.relPath)
        }
        return snapshot.existedBefore == false ? nil : restored.joined(separator: "\n")
    }
}

// MARK: - Applying a rollback across several files

/// Optimistic multi-file write: check every precondition first, write a
/// recovery file, coordinate each write, and undo the files already written
/// if a later one fails.
enum SafeFileMutation {
    struct Change: Codable, Sendable {
        var path: String
        var before: String?
        var after: String?
    }

    @discardableResult
    static func apply(_ changes: [Change], root: URL) throws -> URL {
        let base = root.resolvingSymlinksInPath().standardizedFileURL
        guard Set(changes.map(\.path)).count == changes.count else { throw Failure.invalidPath }
        let urls = try changes.map { change -> URL in
            let url = base.appendingPathComponent(change.path).resolvingSymlinksInPath().standardizedFileURL
            guard url.path.hasPrefix(base.path + "/"), !change.path.hasPrefix("/") else {
                throw Failure.invalidPath
            }
            return url
        }
        // No partial rollback if any file is already newer before we start.
        for (change, url) in zip(changes, urls) {
            guard try read(url) == change.before else { throw Failure.changed(change.path) }
        }
        let backup = base.appendingPathComponent(".atrium/recovery/\(UUID().uuidString).json")
        try FileManager.default.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(changes).write(to: backup, options: .atomic)
        var applied: [(Change, URL)] = []
        do {
            for (change, url) in zip(changes, urls) {
                // NSFileCoordinator write that re-checks `expected` inside the lock
                try replace(url, expected: change.before, replacement: change.after)
                applied.append((change, url))
            }
        } catch {
            var recovered = true
            for (change, url) in applied.reversed() {
                do { try replace(url, expected: change.after, replacement: change.before) }
                catch { recovered = false }
            }
            if !recovered { throw Failure.recovery(backup.path) }
            throw error
        }
        return backup
    }
}
