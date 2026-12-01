import Foundation

/// Stale "offloaded to iCloud" notes: a message whose note still lists a file as offloaded although the archive already shows that
/// file. Many such notes sit on provenance duplicates (a Mac chat.db row whose canonical row is an iPhone row that carries the
/// file), which `attachments-backfill --plan` cannot reach (it edits only the canonical row it attaches to).
///
/// Input TSV (header): `message_id`, `name`, `sha256`, optionally `match` (more columns are ignored). A name leaves the note of
/// `message_id` only when
///   - the message exists and its note lists the name in one reading only (`AttachmentBackfill.noteRemoval`, the backfill's own rule;
///     an ambiguous note is left exactly as it is),
///   - the row the apps show for it (its canonical row, or the message itself when it is canonical) has an attachment with that sha256,
///   - that attachment carries the name (the whole file name, extension included, whatever the case), unless the row's `match` is
///     `alias`: the list's author established that the file is this one under another name, and
///   - that row has not already cleared, in this run or an earlier one (their stored ledgers), as many names of this message with this
///     sha256 as it has such attachments.
/// A shown row left with no note, no text and kind `system` stops being a `system` line (the importer's rule: a system line has no text
/// and no attachment of its own, and this row has the file); a duplicate keeps its kind (the file is on its canonical row, not on it).
/// A note-only row's content_hash follows its new note (as the writer computes it). Nothing else changes: no attachment, media or
/// att_hash is written.
///
/// Dry run unless `apply`. With `apply`, one transaction: the edits, a `source` row (kind `offloaded-notes-clean`, keyed by the list's
/// sha256, so the same list twice is "already applied") and the ledger (one line per input row: old and new note and kind) stored in
/// `import_ledger`.
public enum OffloadedNotesClean {
    public struct Stats: Codable, Equatable, Sendable {
        public var rows = 0
        public var cleared = 0              // the note had no names left and was removed
        public var shortened = 0            // the name left the note, others remain
        public var systemLinesRestored = 0
        public var notListed = 0            // the note does not (or no longer) list the name
        public var ambiguous = 0            // the note reads more than one way: left as it is
        public var notOnShownRow = 0        // the shown row has no attachment with that sha256: left as it is
        public var messageMissing = 0
        public var nameDiffers = 0          // the shown row's file with that sha256 has another name and the list does not call it an alias
        public var fileUsedUp = 0           // that file already stands for another name of this message
        public var messagesChanged = 0
    }

    public enum Status: Equatable, Sendable { case dryRun, applied, alreadyApplied }

    public struct Report: Sendable {
        public var status: Status
        public var stats: Stats
        public var ledger: String
    }

    /// A file name without its folder, composed and lower-cased. The extension counts: `report.pdf` and `report.jpg` are two files.
    static func fileName(_ name: String?) -> String {
        ((name ?? "") as NSString).lastPathComponent.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// Names already cleared per "message id/sha256", from the ledgers of earlier runs.
    static func clearedBefore(_ db: Database) throws -> [String: Int] {
        let st = try db.prepare("SELECT id FROM source WHERE kind = 'offloaded-notes-clean'")
        defer { st.reset() }
        var sources: [Int64] = []
        while try st.step() { sources.append(st.int(0)) }
        var used: [String: Int] = [:]
        for id in sources {
            guard let ledger = try ImportLedger.load(db, sourceID: id) else {
                throw ArchiveError("the ledger of the earlier note cleanup (source \(id)) is missing: what its files stand for is unknown")
            }
            for line in ledger.split(separator: "\n").dropFirst() {
                let f = line.split(separator: "\t", omittingEmptySubsequences: false)
                if f.count > 3, f[3] == "cleared" || f[3] == "shortened" { used["\(f[0])/\(f[2])", default: 0] += 1 }
            }
        }
        return used
    }

    public static func run(list url: URL, into db: Database, apply: Bool, origin: String? = nil) throws -> Report {
        let text = try String(contentsOf: url, encoding: .utf8)
        var lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        guard !lines.isEmpty else { throw ArchiveError("\(url.path) is empty") }
        let header = lines.removeFirst().components(separatedBy: "\t")
        func col(_ n: String) throws -> Int { guard let i = header.firstIndex(of: n) else { throw ArchiveError("the list has no \(n) column") }; return i }
        let cMsg = try col("message_id"), cName = try col("name"), cSha = try col("sha256"), cMatch = header.firstIndex(of: "match")
        var rows: [(Int64, String, String, Bool)] = []
        for (n, l) in lines.enumerated() {
            let f = l.components(separatedBy: "\t")
            guard f.count == header.count, let mid = Int64(f[cMsg]) else { throw ArchiveError("list line \(n + 2) is not a whole row") }
            rows.append((mid, AttachmentPlan.unescape(f[cName]), f[cSha].lowercased(), cMatch.map { f[$0] == "alias" } ?? false))
        }
        let key = "offloaded-notes-clean:" + (try Hashing.sha256Hex(ofFile: url).hex)
        let seen = try db.prepare("SELECT id, stats_json FROM source WHERE sha256 = ?")
        seen.bind(1, key)
        if try seen.step() {
            let id = seen.int(0)
            let s = seen.string(1).flatMap { try? JSONDecoder().decode(Stats.self, from: Data($0.utf8)) } ?? Stats()
            seen.reset()
            return Report(status: .alreadyApplied, stats: s, ledger: try ImportLedger.load(db, sourceID: id) ?? "")
        }
        seen.reset()

        var stats = Stats()
        var out = ["message_id\tname\tsha256\tdecision\told_kind\tnew_kind\told_note\tnew_note"]
        func esc(_ s: String?) -> String { AttachmentPlan.escape(s ?? "") }
        let body: () throws -> Void = {
            let msg = try db.prepare("SELECT note, kind, body, coalesce(canonical_id, id) FROM message WHERE id = ?")
            let shown = try db.prepare("SELECT filename FROM attachment WHERE message_id = ? AND sha256 = ?")
            let upd = try db.prepare("UPDATE message SET note = ?, kind = ? WHERE id = ?")
            let rehash = try db.prepare("UPDATE message SET content_hash = ? WHERE id = ?")
            var used = try clearedBefore(db)   // "message id/sha256" -> names it has cleared
            // The state as edited so far (several names of one message come one row at a time).
            var current: [Int64: (note: String?, kind: String?, body: String?, shownID: Int64)] = [:]
            var original: [Int64: (note: String?, kind: String?)] = [:]
            var order: [Int64] = []
            for (mid, name, sha, alias) in rows {
                stats.rows += 1
                if current[mid] == nil {
                    msg.bind(1, mid)
                    if try msg.step() {
                        current[mid] = (msg.string(0), msg.string(1), msg.string(2), msg.int(3))
                        original[mid] = (msg.string(0), msg.string(1))
                        order.append(mid)
                    }
                    msg.reset()
                }
                guard let c = current[mid] else {
                    stats.messageMissing += 1
                    out.append("\(mid)\t\(esc(name))\t\(sha)\tmessage-missing\t\t\t\t"); continue
                }
                // `new` is the state after the row; nil when nothing changed (a cleared note is a real nil, not "unchanged").
                func log(_ d: String, _ new: (kind: String?, note: String?)? = nil) {
                    let after = new ?? (c.kind, c.note)
                    out.append(["\(mid)", esc(name), sha, d, esc(c.kind), esc(after.kind), esc(c.note), esc(after.note)].joined(separator: "\t"))
                }
                shown.bind(1, c.shownID).bind(2, sha)
                var files: [String?] = []
                while try shown.step() { files.append(shown.string(0)) }
                shown.reset()
                guard !files.isEmpty else { stats.notOnShownRow += 1; log("not-on-shown-row"); continue }
                guard let note = c.note else { stats.notListed += 1; log("not-listed"); continue }
                switch AttachmentBackfill.noteRemoval(name, from: note) {
                case .notListed: stats.notListed += 1; log("not-listed")
                case .ambiguous: stats.ambiguous += 1; log("ambiguous-left")
                case .removed(let n):
                    if !alias, !files.contains(where: { fileName($0) == fileName(name) }) { stats.nameDiffers += 1; log("name-differs-left"); continue }
                    if used["\(mid)/\(sha)", default: 0] >= files.count { stats.fileUsedUp += 1; log("file-used-up-left"); continue }
                    used["\(mid)/\(sha)", default: 0] += 1
                    var kind = c.kind
                    if n == nil { stats.cleared += 1 } else { stats.shortened += 1 }
                    // Only the row that holds the file stops being a system line: a duplicate has no attachment of its own.
                    if n == nil && kind == "system" && c.body == nil && c.shownID == mid { kind = nil; stats.systemLinesRestored += 1 }
                    current[mid] = (n, kind, c.body, c.shownID)
                    log(n == nil ? "cleared" : "shortened", (kind, n))
                }
            }
            for mid in order {
                let c = current[mid]!, o = original[mid]!
                guard c.note != o.note || c.kind != o.kind else { continue }
                stats.messagesChanged += 1
                guard apply else { continue }
                upd.bind(1, c.note).bind(2, c.kind).bind(3, mid); try upd.run()
                if c.body == nil, c.note != o.note {
                    rehash.bind(1, Hashing.fnv1a(Hashing.normalizedBody(c.note))).bind(2, mid); try rehash.run()
                }
            }
        }
        guard apply else {
            try body()
            return Report(status: .dryRun, stats: stats, ledger: out.joined(separator: "\n") + "\n")
        }
        try db.transaction {
            try body()
            let ins = try db.prepare("INSERT INTO source(kind, path, sha256, bytes, imported_at, stats_json) VALUES ('offloaded-notes-clean', ?, ?, 0, ?, ?)")
            ins.bind(1, origin ?? url.path).bind(2, key).bind(3, Int64(Date().timeIntervalSince1970))
                .bind(4, String(decoding: try JSONEncoder().encode(stats), as: UTF8.self))
            try ins.run()
            try ImportLedger.save(db, sourceID: db.lastInsertRowID, body: out.joined(separator: "\n") + "\n")
        }
        return Report(status: .applied, stats: stats, ledger: out.joined(separator: "\n") + "\n")
    }
}
