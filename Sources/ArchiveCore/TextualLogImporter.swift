import Foundation

public struct TextualImportStats: Codable, Equatable, Sendable {
    public var lines = 0                        // rows of the log store read
    public var unreadable = 0                   // rows whose line could not be decoded
    public var channels = 0                     // channel windows named by the settings that hold a line
    public var leftOutNotChannel = 0            // windows the settings do not name as a channel: server consoles, private queries
    public var leftOutNotMessage = 0            // joins, parts, quits, modes, topics, server numerics, notices, commands sent
    public var leftOutEmpty = 0
    public var leftOutNoNick = 0                // a message line with no nickname
    public var leftOutCredential: [String: Int] = [:]   // lines that look like a password or key, by reason (never the text)
    public var heldByList = 0, heldKnown = 0, heldMatches = 0
    public var inserted = 0, actions = 0, fromMe = 0
    public var ownNickNotMarked = 0             // a line by one of the owner's configured nicks that Textual did not mark as the owner's
    public var threads = 0, people = 0
    public var firstTsMs: Int64?, lastTsMs: Int64?
    public init() {}
}

public struct TextualImportReport: Sendable {
    public enum Status: Sendable { case imported, alreadyImported, dryRun }
    public var status: Status
    public var sourceID: Int64
    public var stats: TextualImportStats
    public var channels: [(network: String, channel: String, messages: Int)] = []
}

/// Textual (the Mac IRC client, 5 to 7) keeps the recent scrollback of every window in a Core Data store,
/// `Group Containers/com.codeux.apps.textual/Library/Caches/logControllerHistoricLog_<uuid>.sqlite` (and its `-wal`, which holds
/// the newest lines). Table `ZLOGLINE2`: `ZLOGLINEVIEWIDENTIFIER` = the window's unique identifier, `ZLOGLINEUNIQUEIDENTIFIER`,
/// `ZLOGLINEDATA` = an NSKeyedArchiver `TVCLogLine` (`command`, `lineType`, `memberType` 1 = the owner, `nickname`, `messageBody`,
/// `receivedAt`). The store does not name its windows: Textual's settings plist does (`World Controller Client Configurations`: each
/// connection's `connectionName`, `uniqueIdentifier` and `channelList` of `channelName` + `uniqueIdentifier`).
///
/// Only channel windows the settings name are imported, one group thread per network + channel (service `irc`, key
/// `irc:<network>/<#channel>`, title `#channel (Network)`, `external_id` the window's identifier); a person is a nick on a network
/// (`irc:<network>:<nick>`). Only what people said is a message: `privmsg` lines and actions (`/me`, written `* text`). Server consoles
/// and private queries are left out (in practice they are service-bot windows: NickServ, tracker bots, holding passwords and keys), as
/// are joins, quits, modes, topics, server lines and notices. A line that looks like a credential (an `identify` to NickServ, a tracker
/// bot's `enter` with a key, a passkey or auth key, a 32+ digit hex string) is left out and counted by reason; the ledger never holds text.
/// Add-only (`holdMatches`, same sender), a hold list of source keys (`textual:<window>:<line>`), the ledger renamed after COMMIT.
/// Reading the lines needs NSKeyedUnarchiver, so this runs on a Mac only.
public enum TextualLogImporter {
    public static let kind = "textual-historic-log"

    public struct Channel: Sendable, Equatable { public var network: String; public var name: String }

    /// Channel windows by identifier, from one or more Textual settings plists (a later file wins for a window both name).
    public static func channels(fromSettings urls: [URL]) throws -> [String: Channel] {
        var out: [String: Channel] = [:]
        for url in urls {
            let data = try Data(contentsOf: url)
            guard let root = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
                throw ArchiveError("\(url.path) is not a property list")
            }
            guard let clients = root["World Controller Client Configurations"] as? [[String: Any]] else {
                throw ArchiveError("\(url.path) has no World Controller Client Configurations: not Textual's settings")
            }
            for c in clients {
                let network = (c["connectionName"] as? String) ?? (c["serverAddress"] as? String) ?? "irc"
                for ch in (c["channelList"] as? [[String: Any]]) ?? [] {
                    guard let id = ch["uniqueIdentifier"] as? String, let name = ch["channelName"] as? String, !name.isEmpty else { continue }
                    // Private messages are not saved in the channel list; a channel name starts with #, &, + or !.
                    guard let first = name.first, "#&+!".contains(first) else { continue }
                    out[id] = Channel(network: network, name: name)
                }
            }
        }
        return out
    }

    // MARK: reading one line

    struct Line { var command: String; var lineType: Int; var memberType: Int; var nickname: String?; var body: String; var receivedAt: Date? }

    #if canImport(ObjectiveC)
    @objc(MATextualLogLine) final class LogLine: NSObject, NSCoding {
        let command: String?, lineType: Int, memberType: Int, nickname: String?, body: String?, receivedAt: Date?
        init?(coder c: NSCoder) {
            command = c.decodeObject(forKey: "command") as? String
            lineType = c.decodeInteger(forKey: "lineType")
            memberType = c.decodeInteger(forKey: "memberType")
            nickname = c.decodeObject(forKey: "nickname") as? String
            body = (c.decodeObject(forKey: "messageBody") as? String) ?? (c.decodeObject(forKey: "messageBody") as? NSAttributedString)?.string
            receivedAt = c.decodeObject(forKey: "receivedAt") as? Date
        }
        func encode(with c: NSCoder) {}
    }

    /// Stands in for classes this process does not have.
    @objc(MATextualIgnored) final class Ignored: NSObject, NSCoding {
        init?(coder: NSCoder) { super.init() }
        func encode(with c: NSCoder) {}
    }

    final class Delegate: NSObject, NSKeyedUnarchiverDelegate {
        func unarchiver(_ u: NSKeyedUnarchiver, cannotDecodeObjectOfClassName name: String, originalClasses: [String]) -> AnyClass? { Ignored.self }
    }
    #endif

    static func readLine(_ data: Data) throws -> Line {
        #if !canImport(ObjectiveC)
        throw ArchiveError("Textual's log lines can only be read on a Mac (NSKeyedArchiver with Objective-C class names)")
        #else
        let u = try NSKeyedUnarchiver(forReadingFrom: data)
        u.requiresSecureCoding = false
        let delegate = Delegate()
        u.delegate = delegate
        u.setClass(LogLine.self, forClassName: "TVCLogLine")
        defer { u.finishDecoding() }
        guard let l = u.decodeObject(forKey: NSKeyedArchiveRootObjectKey) as? LogLine, let command = l.command else {
            throw ArchiveError("not a Textual log line")
        }
        return Line(command: command, lineType: l.lineType, memberType: l.memberType, nickname: l.nickname, body: l.body ?? "", receivedAt: l.receivedAt)
        #endif
    }

    // TVCLogLineType: 1 action, 2 action (no highlight), 17 private message, 18 private message (no highlight).
    static let actionTypes: Set<Int> = [1, 2]
    static let messageTypes: Set<Int> = [17, 18]

    /// IRC formatting: bold, colour (with its digits), reset, monospace, reverse, italic, strike-through, underline.
    static func stripFormatting(_ s: String) -> String {
        var out = "", it = Array(s.unicodeScalars), i = 0
        while i < it.count {
            let c = it[i]
            switch c.value {
            case 0x03:
                i += 1
                var n = 0
                while i < it.count, n < 2, ("0"..."9").contains(Character(it[i])) { i += 1; n += 1 }
                if n > 0, i + 1 < it.count, it[i] == ",", ("0"..."9").contains(Character(it[i + 1])) {
                    i += 1; n = 0
                    while i < it.count, n < 2, ("0"..."9").contains(Character(it[i])) { i += 1; n += 1 }
                }
                continue
            case 0x02, 0x0f, 0x11, 0x16, 0x1d, 0x1e, 0x1f: i += 1; continue
            default: out.unicodeScalars.append(c); i += 1
            }
        }
        return out
    }

    /// Why a line looks like a credential, or nil. Checked on every imported line, whoever wrote it.
    static func credentialReason(_ text: String) -> String? {
        let t = text.lowercased()
        func has(_ pattern: String) -> Bool { t.range(of: pattern, options: .regularExpression) != nil }
        // "identify <password>" (or "identify <nick> <password>") typed as a whole line, with or without the NickServ prefix.
        if has(#"^\s*/?identify\s+\S+(\s+\S+)?\s*$"#) { return "nickserv-identify" }
        if has(#"^\s*/?((msg|m|query)\s+)?(ns|nickserv|cs|chanserv)\s+(identify|id|ghost|recover|regain|release|register|set\s+password)\b"#) { return "services-command" }
        if has(#"^\s*/?((msg|m)\s+\S+\s+)?enter\s+[#&]\S*\s+\S+\s+\S+"#) || has(#"^\s*/?((msg|m)\s+\S+\s+)?enter\s+\S+\s+\S+\s+[#&]"#) { return "tracker-enter-key" }
        if has(#"[?&](passkey|torrent_pass|authkey|auth|pid|key)=\w{8,}"#) || has(#"/announce\b"#) { return "announce-url" }
        if has(#"(passkey|torrent_pass|authkey|irckey|irc_key|auth_key)\s*[=:]?\s*\S{6,}"#) { return "passkey" }
        // A gazelle passkey is 32 hex digits; a git or torrent hash (40 or 64) is not caught here, nor a link (an image's hashed file
        // name): a link that carries a key was caught above.
        let bare = t.replacingOccurrences(of: #"(https?|ftp)://\S+"#, with: " ", options: .regularExpression)
        if bare.range(of: #"(^|[^0-9a-f])[0-9a-f]{32}([^0-9a-f]|$)"#, options: .regularExpression) != nil { return "hex-32" }
        if has(#"\bpass(word)?\s*[:=]\s*\S+"#) { return "password" }
        return nil
    }

    // MARK: import

    /// `store` is the historic log `.sqlite`; its `-wal` beside it is read too (it holds the newest lines), from a private copy.
    public static func importLog(at store: URL, settings: [URL], ownNicks: Set<String> = [], into db: Database, origin: String? = nil,
                                 holdKeys: Set<String> = [], dryRun: Bool = false, ledger: URL? = nil) throws -> TextualImportReport {
        let channelOf = try channels(fromSettings: settings)
        guard !channelOf.isEmpty else { throw ArchiveError("the settings name no channel windows") }
        let parts = [store] + ["-wal"].map { URL(fileURLWithPath: store.path + $0) }.filter { FileManager.default.fileExists(atPath: $0.path) }
        var listing = "", bytes: Int64 = 0
        for p in parts { let (h, n) = try Hashing.sha256Hex(ofFile: p); listing += "\(p.lastPathComponent)\t\(h)\n"; bytes += n }
        let key = "textual:" + String(UInt64(bitPattern: Hashing.fnv1a(listing)), radix: 16) + "/\(parts.count)"
            + (holdKeys.isEmpty ? "" : ":hold=\(holdKeys.count)/\(String(UInt64(bitPattern: Hashing.fnv1a(holdKeys.sorted().joined(separator: "\n"))), radix: 16))")
        let seen = try db.prepare("SELECT id, stats_json FROM source WHERE sha256 = ?")
        seen.bind(1, key)
        if try seen.step() {
            let s = seen.string(1).flatMap { try? JSONDecoder().decode(TextualImportStats.self, from: Data($0.utf8)) } ?? TextualImportStats()
            let id = seen.int(0); seen.reset()
            if let ledger, !dryRun, let body = try ImportLedger.load(db, sourceID: id) { try ImportLedger.publish(body, to: ledger) }
            return TextualImportReport(status: .alreadyImported, sourceID: id, stats: s)
        }
        seen.reset()

        // A private copy, so the WAL is applied without touching the original (an immutable open would skip it).
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("textual-log-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tmp) }
        let copy = tmp.appendingPathComponent("log.sqlite")
        try FileManager.default.copyItem(at: store, to: copy)
        if parts.count > 1 { try FileManager.default.copyItem(at: parts[1], to: URL(fileURLWithPath: copy.path + "-wal")) }
        let src = try Database(path: copy.path)
        guard try src.tableExists("ZLOGLINE2") else { throw ArchiveError("\(store.path) is not a Textual historic log (no ZLOGLINE2)") }
        struct Row { var view: String; var uid: String; var created: Double; var data: Data? }
        var rows: [Row] = []
        let q = try src.prepare("SELECT ZLOGLINEVIEWIDENTIFIER, ZLOGLINEUNIQUEIDENTIFIER, ZENTRYCREATIONDATE, ZLOGLINEDATA FROM ZLOGLINE2 ORDER BY ZENTRYCREATIONDATE, Z_PK")
        while try q.step() { rows.append(Row(view: q.string(0) ?? "", uid: q.string(1) ?? "", created: q.double(2), data: q.blob(3))) }

        var out = ["window\tnetwork\tchannel\tline\tts_ms\tts_utc\tdirection\tdecision\twritten_message_id\tthread_id"]
        let iso = ISO8601DateFormatter()
        var stats = TextualImportStats()
        var report: TextualImportReport!
        let own = Set(ownNicks.map { $0.lowercased() })
        let threadsBefore = try db.scalarInt("SELECT coalesce(max(id), 0) FROM thread")
        let known = try db.prepare("SELECT coalesce(canonical_id, id) FROM message WHERE source_key = ? LIMIT 1")
        struct DryRunRollback: Error {}
        var perChannel: [String: Int] = [:]
        do {
            try db.transaction {
                let ins = try db.prepare("INSERT INTO source(kind, path, sha256, bytes, imported_at, stats_json) VALUES (?,?,?,?,?,NULL)")
                ins.bind(1, kind).bind(2, origin ?? store.path).bind(3, key).bind(4, bytes).bind(5, Int64(Date().timeIntervalSince1970))
                try ins.run()
                let sid = db.lastInsertRowID
                let writer = try ArchiveWriter(db: db, sourceID: sid, sourceKind: kind, sourceTier: SourceTier.other)
                writer.holdMatches = true
                writer.matchRequiresSameSender = true
                writer.distinctKeyPrefixes = ["textual:"]     // two lines of the store are two messages, however alike
                var threadOf: [String: Int64] = [:]
                var people = Set<String>()
                for r in rows {
                    stats.lines += 1
                    let ch = channelOf[r.view]
                    func log(_ decision: String, ts: Int64? = nil, fromMe: Bool? = nil, written: Int64? = nil, thread: Int64? = nil) {
                        // Each cell typed on its own: as one literal this is too much for the Linux type checker.
                        let network: String = ch?.network ?? ""
                        let name: String = ch?.name ?? ""
                        let number: String = ts.map { String($0) } ?? ""
                        let time: String = ts.map { iso.string(from: Date(timeIntervalSince1970: Double($0) / 1000)) } ?? ""
                        let direction: String = fromMe.map { $0 ? "out" : "in" } ?? ""
                        let writtenCell: String = written.map { String($0) } ?? ""
                        let threadCell: String = thread.map { String($0) } ?? ""
                        let cells: [String] = [r.view, network, name, r.uid, number, time, direction, decision, writtenCell, threadCell]
                        out.append(cells.joined(separator: "\t"))
                    }
                    guard let data = r.data, let line = try? readLine(data) else { stats.unreadable += 1; log("left-out-unreadable"); continue }
                    let ts = Int64(((line.receivedAt?.timeIntervalSince1970 ?? r.created) * 1000).rounded())
                    let isAction = actionTypes.contains(line.lineType)
                    let isMessage = line.command.lowercased() == "privmsg" && (isAction || messageTypes.contains(line.lineType))
                    let fromMe = line.memberType == 1
                    guard let ch else { stats.leftOutNotChannel += 1; log("left-out-not-a-channel", ts: ts); continue }
                    guard isMessage else { stats.leftOutNotMessage += 1; log("left-out-not-a-message:\(line.command)", ts: ts); continue }
                    guard let nick = line.nickname, !nick.isEmpty else { stats.leftOutNoNick += 1; log("left-out-no-nick", ts: ts); continue }
                    if !fromMe, own.contains(nick.lowercased()) { stats.ownNickNotMarked += 1 }
                    let text = stripFormatting(line.body).trimmingCharacters(in: .whitespacesAndNewlines)
                    if text.isEmpty { stats.leftOutEmpty += 1; log("left-out-empty", ts: ts, fromMe: fromMe); continue }
                    if let why = credentialReason(text) {
                        stats.leftOutCredential[why, default: 0] += 1; log("left-out-credential:\(why)", ts: ts, fromMe: fromMe); continue
                    }
                    let sourceKey = "textual:\(r.view):\(r.uid)"
                    if holdKeys.contains(sourceKey) { stats.heldByList += 1; log("left-out-hold-list", ts: ts, fromMe: fromMe); continue }
                    known.bind(1, sourceKey)
                    if try known.step() { known.reset(); stats.heldKnown += 1; log("held-source-key", ts: ts, fromMe: fromMe); continue }
                    known.reset()
                    var rec = MessageRecord(participants: [], sender: nil, tsMs: ts, isFromMe: fromMe, service: "irc", body: isAction ? "* " + text : text, sourceKey: sourceKey)
                    if !fromMe {
                        let h = ServiceHandle.irc(network: ch.network, nick: nick)
                        rec.participantHandles = [h]; rec.senderHandle = h
                        people.insert(h.normalized)
                    }
                    writer.threadKey = "irc:\(ServiceHandle.ircNetworkKey(ch.network))/\(ch.name.lowercased())"
                    writer.threadKeyIsGroup = true
                    switch try writer.add(rec) {
                    case .inserted:
                        stats.inserted += 1
                        if isAction { stats.actions += 1 }
                        if fromMe { stats.fromMe += 1 }
                        stats.firstTsMs = min(stats.firstTsMs ?? ts, ts); stats.lastTsMs = max(stats.lastTsMs ?? ts, ts)
                        threadOf[r.view] = writer.lastThreadID
                        perChannel[r.view, default: 0] += 1
                        log("new", ts: ts, fromMe: fromMe, written: writer.lastMessageID, thread: writer.lastThreadID)
                    case .duplicate:
                        stats.heldMatches += 1
                        log("held-match", ts: ts, fromMe: fromMe, thread: writer.lastThreadID)
                    }
                }
                let up = try db.prepare("UPDATE thread SET service = 'irc', origin = 'group', title = coalesce(title, ?), external_id = coalesce(external_id, ?) WHERE id = ? AND id > ?")
                for (view, thread) in threadOf {
                    guard let ch = channelOf[view] else { continue }
                    up.bind(1, "\(ch.name) (\(ch.network))").bind(2, "textual:\(view)").bind(3, thread).bind(4, threadsBefore)
                    try up.run()
                }
                stats.threads = Set(threadOf.values).count
                stats.channels = threadOf.count
                stats.people = people.count
                let st = try db.prepare("UPDATE source SET stats_json = ? WHERE id = ?")
                st.bind(1, String(decoding: try JSONEncoder().encode(stats), as: UTF8.self)).bind(2, sid)
                try st.run()
                try ImportLedger.save(db, sourceID: sid, body: out.joined(separator: "\n") + "\n")
                report = TextualImportReport(status: dryRun ? .dryRun : .imported, sourceID: sid, stats: stats,
                                             channels: perChannel.compactMap { v, n in channelOf[v].map { ($0.network, $0.name, n) } }
                                                .sorted { ($0.network, -$0.messages) < ($1.network, -$1.messages) })
                if dryRun { throw DryRunRollback() }
            }
        } catch is DryRunRollback {}
        if let ledger {
            if dryRun { try ImportLedger.publish(out.joined(separator: "\n") + "\n", to: ledger) }
            else if let body = try ImportLedger.load(db, sourceID: report.sourceID) { try ImportLedger.publish(body, to: ledger) }
        }
        return report
    }
}
