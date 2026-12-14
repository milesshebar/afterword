import Foundation

public struct HingeImportStats: Codable, Equatable, Sendable {
    public var matches = 0                 // conversations (match ids) in chat_message.csv
    public var messages = 0                // chat_message.csv rows read
    public var voiceNotes = 0              // chat_voice_note.csv rows read
    public var inserted = 0
    public var sent = 0, received = 0      // of inserted
    public var voiceNotesStored = 0        // of inserted: messages carrying a voice note
    public var voiceNotesPlaced = 0        // of those: put in a conversation by the chat messages around it
    public var voiceNotesUnplaced = 0      // of those: no single conversation around it, so in the "match unknown" thread
    public var voiceNotesMissing = 0       // a voice note row whose file is not in the export (left out)
    public var quoted = 0                  // of inserted: has_quote true (the export does not say what was quoted)
    public var heldMatches = 0             // a row matching it already in the archive (an earlier export): not written
    public var leftOutEmpty = 0
    public var leftOutNoDate = 0
    public var leftOutUnknownAction = 0    // an action other than sent / received
    public var mediaNewFiles = 0
    public var mediaNewBytes = 0
    public var threadsNew = 0
    public var people = 0                  // distinct matches written to
    public var firstTsMs: Int64?, lastTsMs: Int64?
    /// Something that should have been read was not: a later run reads the export again.
    public var incomplete: Bool { leftOutNoDate > 0 || leftOutUnknownAction > 0 || voiceNotesMissing > 0 }
    public init() {}
}

public struct HingeImportReport: Sendable {
    public enum Status: Sendable { case imported, alreadyImported, dryRun }
    public var status: Status
    public var sourceID: Int64
    public var stats: HingeImportStats
}

/// The chats of a Hinge data export ("Download My Data": a zip of one folder per table, each a CSV and a `.txt` describing it),
/// unzipped. Read:
///
/// - `chat_message/chat_message.csv` (`message`, `action`, `timestamp`, `match_id`, `has_quote`): one row per message of a match
///   that was still active when the export was made. `action` is `sent` (the owner's) or `received`; `timestamp` is ISO 8601 UTC.
///   Real exports carry only the owner's own messages, all `sent`.
/// - `chat_voice_note/chat_voice_note.csv` (`file_url`, `timestamp`, `action`, `match_id`, `has_quote`) and the audio beside it,
///   named by the last part of `file_url`: each voice note is a message with the audio attached.
///
/// Matches have no names in the export, only `match_<n>`, and `n` is numbered within each file in order of the match's first row
/// (the voice note file's only match is `match_1` whatever the chat file calls that match). So:
///
/// - A match is a `hinge:<instant of its first chat message>` handle (kind `hinge-match`), raw spelling `Hinge match <n>`: a later
///   export that numbers the matches differently still finds the same person and thread. Nobody is joined to an existing person.
/// - A voice note goes into the conversation whose chat messages surround it: every chat message within `voicePlacementWindow`
///   of it belongs to one match. Otherwise (none, or more than one match) it goes into one thread of its own, "Hinge (match
///   unknown)". The voice file's `match_id` is never used. The ledger says which.
///
/// Each match is a 1:1 thread, `service = 'hinge'`. Always add-only, with the writer's duplicate rule on (a message an earlier
/// import holds is not written again). One ledger line per row read.
public enum HingeImporter {
    public static let kind = "hinge-export"
    public static let service = "hinge"
    static let keyPrefix = "hinge:"
    static let unknownMatchKey = "hinge:match-unknown"
    public static let voicePlacementWindowMs: Int64 = 10 * 60 * 1000
    static let ledgerHeader = "match\tsource_key\tts_ms\tts_utc\tdirection\tdecision\tarchive_message_id\tarchive_thread_id\twritten_message_id"

    struct Rollback: Error {}

    /// A folder (the unzipped export) with `chat_message/chat_message.csv`.
    public static func detect(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.appendingPathComponent("chat_message/chat_message.csv").path)
    }

    // MARK: reading

    /// RFC 4180 CSV: quoted fields may hold commas, newlines and doubled quotes. Rows as arrays of cells; CRLF and LF both end a row.
    static func csvRows(_ text: String) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var cell = ""
        var quoted = false, atStart = true
        var it = Array(text.unicodeScalars)[...]
        if it.first == "\u{FEFF}" { it = it.dropFirst() }
        var i = it.startIndex
        func endCell() { row.append(cell); cell = ""; atStart = true }
        func endRow() { endCell(); if !(row.count == 1 && row[0].isEmpty) { rows.append(row) }; row = [] }
        while i < it.endIndex {
            let c = it[i]
            if quoted {
                if c == "\"" {
                    if it.index(after: i) < it.endIndex, it[it.index(after: i)] == "\"" { cell.unicodeScalars.append("\""); i = it.index(after: i) }
                    else { quoted = false }
                } else { cell.unicodeScalars.append(c) }
            } else if c == "\"", atStart {
                quoted = true; atStart = false
            } else if c == "," {
                endCell()
            } else if c == "\r" {
                if it.index(after: i) < it.endIndex, it[it.index(after: i)] == "\n" { i = it.index(after: i) }
                endRow()
            } else if c == "\n" {
                endRow()
            } else {
                cell.unicodeScalars.append(c); atStart = false
            }
            i = it.index(after: i)
        }
        if !cell.isEmpty || !row.isEmpty { endRow() }
        return rows
    }

    /// The rows of a CSV as dictionaries by its header line.
    static func table(_ url: URL) throws -> [[String: String]] {
        let rows = csvRows(try String(contentsOf: url, encoding: .utf8))
        guard let header = rows.first else { return [] }
        return rows.dropFirst().map { r in
            var d: [String: String] = [:]
            for (i, h) in header.enumerated() where i < r.count { d[h] = r[i] }
            return d
        }
    }

    /// `2005-03-01T10:00:00.000Z` (fractional seconds optional), UTC.
    static func date(_ s: String?) -> Int64? {
        guard let s = s?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return Int64((d.timeIntervalSince1970 * 1000).rounded()) }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s).map { Int64($0.timeIntervalSince1970 * 1000) }
    }

    public static func iso(_ ms: Int64) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }

    /// `Hinge match 7` for `match_7`; any other id as it is.
    static func label(_ matchID: String) -> String {
        if matchID.hasPrefix("match_"), let n = Int(matchID.dropFirst(6)) { return "Hinge match \(n)" }
        return "Hinge match " + matchID
    }

    struct Row { var match: String; var ts: Int64?; var action: String; var text: String; var quote: Bool; var voiceFile: String?; var line: Int }

    // MARK: import

    public static func importExport(at folder: URL, into db: Database, root: ArchiveRoot, origin: String? = nil,
                                    dryRun: Bool = false, ledger: URL? = nil, allowIncomplete: Bool = false) throws -> HingeImportReport {
        let fm = FileManager.default
        let chatURL = folder.appendingPathComponent("chat_message/chat_message.csv")
        guard fm.fileExists(atPath: chatURL.path) else { throw ArchiveError("no chat_message/chat_message.csv in \(folder.path) (expected an unzipped Hinge export)") }
        let voiceDir = folder.appendingPathComponent("chat_voice_note")
        let voiceURL = voiceDir.appendingPathComponent("chat_voice_note.csv")

        // Everything read, listed with its SHA-256: the source key.
        var read = [chatURL]
        var audioByName: [String: URL] = [:]
        if fm.fileExists(atPath: voiceURL.path) {
            read.append(voiceURL)
            for n in try fm.contentsOfDirectory(atPath: voiceDir.path).sorted() where !n.hasPrefix(".") && !n.hasSuffix(".csv") && !n.hasSuffix(".txt") {
                let u = voiceDir.appendingPathComponent(n)
                read.append(u); audioByName[n] = u
            }
        }
        let basePath = folder.standardizedFileURL.path + "/"
        var listing = "", bytes: Int64 = 0
        for f in read {
            let (h, n) = try Hashing.sha256Hex(ofFile: f)
            listing += "\(String(f.standardizedFileURL.path.dropFirst(basePath.count)))\t\(h)\n"; bytes += n
        }
        let key = "hinge-export:" + Data(listing.utf8).withUnsafeBytes { Hashing.sha256Hex($0) }
        let (done, sourceKey) = try earlierImport(db, key: key, ledger: ledger)
        if let done { return done }

        var rows: [Row] = []
        for (i, r) in try table(chatURL).enumerated() {
            rows.append(Row(match: r["match_id"] ?? "", ts: date(r["timestamp"]), action: (r["action"] ?? "").lowercased(),
                            text: r["message"] ?? "", quote: r["has_quote"]?.lowercased() == "true", voiceFile: nil, line: i + 2))
        }
        var voice: [Row] = []
        if fm.fileExists(atPath: voiceURL.path) {
            for (i, r) in try table(voiceURL).enumerated() {
                let url = r["file_url"] ?? ""
                // In steps: as one expression this is slow for the type checker.
                let path: String = url.split(separator: "?").first.map { String($0) } ?? url
                let name: String = path.split(separator: "/").last.map { String($0) } ?? url
                voice.append(Row(match: r["match_id"] ?? "", ts: date(r["timestamp"]), action: (r["action"] ?? "").lowercased(),
                                 text: "", quote: r["has_quote"]?.lowercased() == "true", voiceFile: name, line: i + 2))
            }
        }

        // A match's key: the instant of its first chat message (stable across exports; the numbers are not).
        var firstTs: [String: Int64] = [:]
        for r in rows { if let t = r.ts { firstTs[r.match] = min(firstTs[r.match] ?? t, t) } }
        func matchKey(_ m: String) -> String { firstTs[m].map { keyPrefix + iso($0) } ?? keyPrefix + "undated-" + m }
        func handle(_ m: String) -> ServiceHandle {
            m.isEmpty ? ServiceHandle.hinge(key: unknownMatchKey, label: "Hinge (match unknown)") : ServiceHandle.hinge(key: matchKey(m), label: label(m))
        }
        /// The chat match a voice note belongs to: the one match of every chat message near it, or "" when there is none or several.
        func place(_ ts: Int64) -> String {
            let near = Set(rows.filter { $0.ts.map { abs($0 - ts) <= voicePlacementWindowMs } ?? false }.map(\.match))
            return near.count == 1 ? near.first! : ""
        }

        var out = [ledgerHeader]
        var stats = HingeImportStats()
        stats.matches = Set(rows.map(\.match)).count
        stats.messages = rows.count
        stats.voiceNotes = voice.count
        var report: HingeImportReport!
        let store = MediaStore(root: root)
        var published: [URL] = []
        do {
            try db.transaction {
                let ins = try db.prepare("INSERT INTO source(kind, path, sha256, bytes, imported_at, stats_json) VALUES (?,?,?,?,?,NULL)")
                ins.bind(1, kind).bind(2, origin ?? folder.path).bind(3, sourceKey).bind(4, bytes).bind(5, Int64(Date().timeIntervalSince1970))
                try ins.run()
                let sid = db.lastInsertRowID
                let threadsBefore = try db.scalarInt("SELECT coalesce(max(id), 0) FROM thread")
                let writer = try ArchiveWriter(db: db, sourceID: sid, sourceKind: kind, sourceTier: SourceTier.other)
                writer.holdMatches = true
                writer.holdOnce = true
                writer.matchRequiresAttachments = true
                writer.distinctKeyPrefixes = [keyPrefix]
                var people = Set<String>()
                var touched = Set<Int64>()
                var pending: [(url: URL, name: String, sha: String, path: String)] = []
                var newBlobs = Set<String>()

                // Oldest first; the file's order breaks ties.
                let all = (rows + voice).sorted { a, b in
                    if a.ts != b.ts { return (a.ts ?? .min) < (b.ts ?? .min) }
                    if (a.voiceFile == nil) != (b.voiceFile == nil) { return a.voiceFile == nil }
                    return a.line < b.line
                }
                for r in all {
                    let isVoice = r.voiceFile != nil
                    let outgoing = r.action == "sent"
                    var match = r.match
                    var decisionSuffix = ""
                    if isVoice, let ts = r.ts {
                        match = place(ts)
                        decisionSuffix = match.isEmpty ? "-voice-match-unknown" : "-voice-placed-by-time"
                    }
                    let h = handle(match)
                    var skey = h.normalized + ":" + (r.ts.map { String($0) } ?? "line\(r.line)") + ":" + r.action
                    if let v = r.voiceFile { skey += ":voice:" + v }
                    let matchCell = isVoice ? "voice:\(r.match)->\(match.isEmpty ? "unknown" : match)" : r.match
                    func log(_ decision: String, archive: Int64? = nil, thread: Int64? = nil, written: Int64? = nil) {
                        // Each cell typed on its own: as one literal this is too much for the Linux type checker.
                        let number: String = r.ts.map { String($0) } ?? ""
                        let time: String = r.ts.map { iso($0) } ?? ""
                        let direction: String = outgoing ? "out" : "in"
                        var cells: [String] = [matchCell, skey, number, time, direction, decision]
                        for id in [archive, thread, written] {
                            let cell: String = id.map { String($0) } ?? ""
                            cells.append(cell)
                        }
                        out.append(cells.joined(separator: "\t"))
                    }
                    guard let ts = r.ts else { stats.leftOutNoDate += 1; log("left-out-no-date"); continue }
                    guard outgoing || r.action == "received" else { stats.leftOutUnknownAction += 1; log("left-out-unknown-action:" + r.action); continue }
                    var atts: [AttachmentRecord] = []
                    var blob: (url: URL, name: String, sha: String, path: String, bytes: Int, new: Bool)?
                    if let v = r.voiceFile {
                        guard let url = audioByName[v] else { stats.voiceNotesMissing += 1; log("left-out-voice-file-missing"); continue }
                        let data = try Data(contentsOf: url)
                        let mime = MetaImporter.mimeByExtension[url.pathExtension.lowercased()] ?? "audio/aac"
                        let sha = data.withUnsafeBytes { Hashing.sha256Hex($0) }
                        let existing = writer.existingMediaPath(sha256: sha)
                        let rp = existing ?? store.relativePath(sha256: sha, ext: MediaStore.fileExtension(mime: mime, filename: v))
                        blob = (url, v, sha, rp, data.count, existing == nil)
                        atts.append(AttachmentRecord(mime: mime, filename: v, sha256: sha, relativePath: rp, bytes: data.count))
                    }
                    let text = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if text.isEmpty, atts.isEmpty { stats.leftOutEmpty += 1; log("left-out-empty"); continue }
                    var rec = MessageRecord(participants: [], sender: nil, tsMs: ts, isFromMe: outgoing, service: service,
                                            body: text.isEmpty ? nil : text, sourceKey: skey, attachments: atts)
                    rec.participantHandles = [h]
                    if !outgoing { rec.senderHandle = h }
                    switch try writer.add(rec) {
                    case .inserted:
                        stats.inserted += 1
                        if outgoing { stats.sent += 1 } else { stats.received += 1 }
                        if r.quote { stats.quoted += 1 }
                        if isVoice {
                            stats.voiceNotesStored += 1
                            if match.isEmpty { stats.voiceNotesUnplaced += 1 } else { stats.voiceNotesPlaced += 1 }
                        }
                        if let b = blob {
                            pending.append((b.url, b.name, b.sha, b.path))
                            if b.new, newBlobs.insert(b.sha).inserted { stats.mediaNewFiles += 1; stats.mediaNewBytes += b.bytes }
                        }
                        stats.firstTsMs = min(stats.firstTsMs ?? ts, ts); stats.lastTsMs = max(stats.lastTsMs ?? ts, ts)
                        people.insert(h.normalized)
                        touched.insert(writer.lastThreadID)
                        log("new" + decisionSuffix, thread: writer.lastThreadID, written: writer.lastMessageID)
                    case .duplicate:
                        stats.heldMatches += 1
                        log("held-match" + decisionSuffix, archive: writer.lastHeldID, thread: writer.lastThreadID)
                    }
                }
                stats.people = people.count
                let up = try db.prepare("UPDATE thread SET service = ?, origin = 'dm' WHERE id = ? AND id > ?")
                for t in touched.sorted() where t > threadsBefore {
                    up.bind(1, service).bind(2, t).bind(3, threadsBefore)
                    try up.run()
                    stats.threadsNew += 1
                }
                if !dryRun {
                    if !allowIncomplete { try requireComplete(stats) }
                    // Only now, with every row decided: nothing held or refused leaves a file behind.
                    for p in pending {
                        let data = try Data(contentsOf: p.url)
                        let mime = MetaImporter.mimeByExtension[p.url.pathExtension.lowercased()] ?? "audio/aac"
                        let stored = try data.withUnsafeBytes { try store.store($0, mime: mime, filename: p.name, lookup: { _ in p.path }) }
                        if stored.wasNew { published.append(root.resolve(relativePath: stored.relativePath)) }
                        guard stored.sha256 == p.sha else { throw ArchiveError("\(p.url.lastPathComponent) changed while it was being imported") }
                    }
                }
                let st = try db.prepare("UPDATE source SET stats_json = ? WHERE id = ?")
                st.bind(1, String(decoding: try JSONEncoder().encode(stats), as: UTF8.self)).bind(2, sid)
                try st.run()
                try ImportLedger.save(db, sourceID: sid, body: out.joined(separator: "\n") + "\n")
                report = HingeImportReport(status: dryRun ? .dryRun : .imported, sourceID: sid, stats: stats)
                if dryRun { throw Rollback() }
            }
        } catch is Rollback {
        } catch {
            for f in published { try? fm.removeItem(at: f) }
            throw error
        }
        if let ledger {
            if dryRun { try ImportLedger.publish(out.joined(separator: "\n") + "\n", to: ledger) }
            else if let body = try ImportLedger.load(db, sourceID: report.sourceID) { try ImportLedger.publish(body, to: ledger) }
        }
        return report
    }

    static func requireComplete(_ stats: HingeImportStats) throws {
        guard stats.incomplete else { return }
        throw ArchiveError("""
            \(stats.leftOutNoDate) undated rows, \(stats.leftOutUnknownAction) of an unknown action and \(stats.voiceNotesMissing) voice notes \
            whose file is missing. Nothing was written. --dry-run --ledger lists them; pass --allow-incomplete to import the rest.
            """)
    }

    /// The earlier import of this export, if it is final; otherwise the key the new source row takes (numbered when an incomplete
    /// import is being read again: what it wrote is held by the duplicate rule).
    static func earlierImport(_ db: Database, key: String, ledger: URL?) throws -> (done: HingeImportReport?, key: String) {
        let seen = try db.prepare("SELECT id, stats_json, (SELECT count(*) FROM source WHERE sha256 = ?1 OR sha256 LIKE ?1 || '#%') "
                                  + "FROM source WHERE sha256 = ?1 OR sha256 LIKE ?1 || '#%' ORDER BY id DESC LIMIT 1")
        seen.bind(1, key)
        defer { seen.reset() }
        guard try seen.step() else { return (nil, key) }
        let id = seen.int(0), count = seen.int(2)
        let s = seen.string(1).flatMap { try? JSONDecoder().decode(HingeImportStats.self, from: Data($0.utf8)) } ?? HingeImportStats()
        if s.incomplete { return (nil, "\(key)#\(count + 1)") }
        if let ledger, let body = try ImportLedger.load(db, sourceID: id) { try ImportLedger.publish(body, to: ledger) }
        return (HingeImportReport(status: .alreadyImported, sourceID: id, stats: s), key)
    }
}
