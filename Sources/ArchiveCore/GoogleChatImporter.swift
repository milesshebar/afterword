import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

public struct GoogleChatImportStats: Codable, Equatable, Sendable {
    public var entries = 0                 // mbox: mail entries; Takeout: conversation folders
    public var emailsLeftOut = 0           // mbox entries with no chat XML (ordinary emails filed under the Chats label)
    public var unreadable = 0              // mbox entries whose chat XML does not parse; Takeout folders whose JSON does not, or lists no members
    public var messages = 0                // chat messages read
    public var inserted = 0
    public var system = 0                  // of inserted: system lines (voice/video invitations, calls)
    public var heldMatches = 0             // a row matching it already in the archive (another source or an earlier export): not written
    public var heldLacksFiles = 0          // of heldMatches: held by its own id, with a file the archive's row does not have
    public var repeatsInFile = 0           // the same message twice in the export (same sender, recipient, millisecond and text)
    public var leftOutEmpty = 0            // no text and nothing attached (typing notices, empty room lines)
    public var leftOutGap = 0              // the archive's own "gap" markers
    public var leftOutRoomNotice = 0       // a chat room's own lines (invitations sent by the room)
    public var leftOutNotMine = 0          // neither sender nor recipient is the account owner
    public var leftOutBot = 0              // a bot's message, or a conversation with a bot only
    public var leftOutNoDate = 0
    public var reactions = 0
    public var attachments = 0
    public var attachmentsMissing = 0      // named in messages.json, not in the folder (named in the body instead)
    public var mediaNewFiles = 0
    public var mediaNewBytes = 0
    public var threadsNew = 0
    public var people = 0                  // distinct other people written
    public var firstTsMs: Int64?, lastTsMs: Int64?
    public var owner: [String]?            // the owner addresses this import used (given and inferred)
    /// Something that should have been read was not: a later run reads the export again.
    public var incomplete: Bool { unreadable > 0 || leftOutNotMine > 0 }
    public init() {}
}

public struct GoogleChatImportReport: Sendable {
    public enum Status: Sendable { case imported, alreadyImported, dryRun }
    public var status: Status
    public var sourceID: Int64
    public var stats: GoogleChatImportStats
    public var me: [String]
    public var inferred: [String] = []     // of `me`: Google+ ids taken from the export, not named by the caller or user_info
}

/// Google's two chat exports, as one service (`gchat`, "Google Chat"):
///
/// - **Gmail's Chats label** (`Takeout/Mail/Chat.mbox`): Google Talk / Gchat history. One mail entry per saved conversation stretch;
///   its `text/xml` part is a `con:conversation` of XMPP `message` stanzas (`from`, `to`, `type="groupchat"` with the real sender in `jid`,
///   `body`, `time ms` in UTC milliseconds). Entries with no XML part are ordinary emails (replies to "messages sent while you were offline")
///   and are left out. Group chats are `private-chat-…@groupchat.google.com` rooms: one group thread per room (`gchat-room:<room>`),
///   members = every sender seen. Hangouts-era stanzas between Google+ ids (`…@public.talk.google.com`) carry `int:from-name`; an incoming one
///   is addressed to the owner's own Google+ id, which is learned from it when the owner is known to talk with its sender.
/// - **Google Chat Takeout** (`Takeout/Google Chat`): `Users/User <id>/user_info.json` (the account owner) and `Groups/<DM|Space> <id>/group_info.json` +
///   `messages.json` (classic Hangouts and the newer Chat product). Times are "Saturday, February 3, 2001 at 4:05:06 PM UTC"
///   (seconds); an edited message has no `created_date` and keeps its first version's time in `previous_message_versions`. Attached files sit
///   beside messages.json as `File-<name>` (`:` written `_`, a repeated name numbered `(1)`, `(2)` …) and are stored in the media store.
///   A DM whose other member deleted their account lists only the owner; its "Deleted User" becomes one person per DM (`gchat:deleted:<id>`).
///   Spaces are group threads keyed `gchat-space:<id>`. Bots and their conversations are left out.
///
/// People are `gchat:<address>` handles (kind `gchat-user`), never plain email handles: an address someone also used for iMessage stays a
/// separate person until the people view links them. A 1:1 conversation from either export lands in the same thread (keyed by the other
/// person), so the mbox and the Takeout meet there, and the writer's duplicate rule (same thread, direction and text within 2 s) holds the
/// second copy of a message both exports carry (two messages of one export format with different source keys are never matched; in a group
/// the sender must agree; one existing row holds at most one message of a run; a message with files is held only by a row that has all of
/// them). A held message is not written at all, so reactions and edit history that only the held copy carries are not added to the row
/// already there; a message matched by its own id is held even if this export has a file the earlier one lacked (counted, and ledgered
/// `held-match-lacks-files`, so you can fetch it from the export). Always add-only. One ledger
/// line per message (and per left-out email), stored in the archive with the import and published after COMMIT. Idempotent: the source key
/// is the mbox's SHA-256, or the Takeout's file list with each file's SHA-256.
///
/// `--me` is taken at your word where nothing in the export can contradict it (a Space, or an export that only holds your conversations
/// with that one person): read the `you =` line of a `--dry-run` before importing.
///
/// An import that would leave something unread (a conversation that does not parse or lists no members, a message that is neither from nor to the owner, a
/// direct conversation whose members are all owner addresses) writes nothing unless the caller allows it; such an import is read again by a later run. An export imported under one set of owner
/// addresses is not imported again under another.
public enum GoogleChatImporter {
    public static let mboxKind = "gchat-mbox"
    public static let takeoutKind = "google-chat-takeout"
    public static let service = "gchat"
    public static let nameOrigin = "google-chat"
    static let ledgerHeader = "entry\tsource_key\tts_ms\tts_utc\tdirection\tdecision\tarchive_message_id\tarchive_thread_id\twritten_message_id"

    /// One decided message as a ledger line. Each cell is typed on its own: as one literal this is too much for the Linux type checker.
    private static func ledgerRow(_ entry: String, _ key: String, _ ms: Int64?, outgoing: Bool, _ decision: String, _ ids: [Int64?]) -> String {
        let number: String = ms.map { String($0) } ?? ""
        let time: String = ms.map { iso($0) } ?? ""
        let direction: String = outgoing ? "out" : "in"
        var cells: [String] = [entry, key, number, time, direction, decision]
        for id in ids {
            let cell: String = id.map { String($0) } ?? ""
            cells.append(cell)
        }
        return cells.joined(separator: "\t")
    }

    struct DryRunRollback: Error {}

    // MARK: mbox

    struct MailEntry { var index: Int; var headers: [(String, String)]; var body: Data }

    /// Splits an mbox on its `From ` separator lines (Gmail writes `From <digits>@xxx <date>`); CRLF and LF both work.
    static func mailEntries(_ data: Data) -> [MailEntry] {
        var out: [MailEntry] = []
        let bytes = [UInt8](data)
        var lineStarts: [Int] = []
        var i = 0
        let n = bytes.count
        // Separator lines: "From " at the start of a line, then a token containing "@", then a space.
        func isSeparator(_ s: Int) -> Bool {
            guard s + 5 < n, bytes[s] == 0x46, bytes[s + 1] == 0x72, bytes[s + 2] == 0x6F, bytes[s + 3] == 0x6D, bytes[s + 4] == 0x20 else { return false }
            var j = s + 5, at = false
            while j < n, bytes[j] != 0x20, bytes[j] != 0x0A { if bytes[j] == 0x40 { at = true }; j += 1 }
            return at && j < n && bytes[j] == 0x20
        }
        if isSeparator(0) { lineStarts.append(0) }
        while i < n {
            if bytes[i] == 0x0A, i + 1 < n, isSeparator(i + 1) { lineStarts.append(i + 1) }
            i += 1
        }
        for (k, s) in lineStarts.enumerated() {
            let e = k + 1 < lineStarts.count ? lineStarts[k + 1] : n
            var bodyStart = s
            while bodyStart < e, bytes[bodyStart] != 0x0A { bodyStart += 1 }
            let msg = Data(bytes[min(bodyStart + 1, e)..<e])
            let (h, b) = splitHeaders(msg)
            out.append(MailEntry(index: k, headers: h, body: b))
        }
        return out
    }

    /// Headers (unfolded, in order) and the body after the first blank line.
    static func splitHeaders(_ d: Data) -> ([(String, String)], Data) {
        let bytes = [UInt8](d)
        var i = 0, end = bytes.count, bodyStart = bytes.count
        while i < bytes.count {
            if bytes[i] == 0x0A {
                if i + 1 < bytes.count, bytes[i + 1] == 0x0A { end = i; bodyStart = i + 2; break }
                if i + 2 < bytes.count, bytes[i + 1] == 0x0D, bytes[i + 2] == 0x0A { end = i; bodyStart = i + 3; break }
            }
            i += 1
        }
        if i == 0, !bytes.isEmpty, bytes[0] == 0x0A { return ([], Data(bytes.dropFirst())) }
        let text = String(decoding: bytes[0..<min(end, bytes.count)], as: UTF8.self).replacingOccurrences(of: "\r", with: "")
        var headers: [(String, String)] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if let f = line.first, f == " " || f == "\t", !headers.isEmpty {
                headers[headers.count - 1].1 += " " + line.trimmingCharacters(in: .whitespaces)
            } else if let c = line.firstIndex(of: ":") {
                headers.append((line[..<c].lowercased(), line[line.index(after: c)...].trimmingCharacters(in: .whitespaces)))
            }
        }
        return (headers, bodyStart < bytes.count ? Data(bytes[bodyStart...]) : Data())
    }

    static func header(_ h: [(String, String)], _ name: String) -> String? { h.first { $0.0 == name }?.1 }

    static func param(_ value: String, _ name: String) -> String? {
        for part in value.split(separator: ";").dropFirst() {
            let kv = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if kv.count == 2, kv[0].lowercased() == name { return kv[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
        }
        return nil
    }

    /// The decoded `text/xml` part of a mail entry, searching nested multiparts.
    static func xmlPart(headers: [(String, String)], body: Data) -> Data? {
        let ct = header(headers, "content-type") ?? "text/plain"
        let type = ct.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        if type.hasPrefix("multipart/"), let boundary = param(ct, "boundary") {
            for part in splitMultipart(body, boundary: boundary) {
                let (h, b) = splitHeaders(part)
                if let x = xmlPart(headers: h, body: b) { return x }
            }
            return nil
        }
        guard type == "text/xml" else { return nil }
        switch (header(headers, "content-transfer-encoding") ?? "7bit").lowercased() {
        case "quoted-printable": return decodeQuotedPrintable(body)
        // A part that does not decode is still a chat part: no data, so the entry counts as unreadable, not as an email.
        case "base64": return Data(base64Encoded: String(decoding: body, as: UTF8.self).filter { !$0.isWhitespace }) ?? Data()
        default: return body
        }
    }

    static func splitMultipart(_ body: Data, boundary: String) -> [Data] {
        let text = [UInt8](body)
        let delim = [UInt8](("--" + boundary).utf8)
        var parts: [Data] = []
        var starts: [(Int, Int)] = []   // (line start, content start)
        var i = 0
        while i + delim.count <= text.count {
            if (i == 0 || text[i - 1] == 0x0A), text[i] == 0x2D, Array(text[i..<(i + delim.count)]) == delim {
                var j = i + delim.count
                while j < text.count, text[j] != 0x0A { j += 1 }
                starts.append((i, min(j + 1, text.count)))
                i = j
            }
            i += 1
        }
        for k in 0..<max(0, starts.count - 1) {
            var e = starts[k + 1].0
            if e > 0, text[e - 1] == 0x0A { e -= 1 }
            if e > 0, text[e - 1] == 0x0D { e -= 1 }
            if starts[k].1 <= e { parts.append(Data(text[starts[k].1..<e])) }
        }
        return parts
    }

    static func decodeQuotedPrintable(_ d: Data) -> Data {
        let b = [UInt8](d)
        var out: [UInt8] = []
        out.reserveCapacity(b.count)
        func hex(_ c: UInt8) -> UInt8? {
            switch c { case 0x30...0x39: return c - 0x30; case 0x41...0x46: return c - 0x37; case 0x61...0x66: return c - 0x57; default: return nil }
        }
        var i = 0
        while i < b.count {
            if b[i] == 0x3D {
                if i + 1 < b.count, b[i + 1] == 0x0A { i += 2; continue }
                if i + 2 < b.count, b[i + 1] == 0x0D, b[i + 2] == 0x0A { i += 3; continue }
                if i + 2 < b.count, let h = hex(b[i + 1]), let l = hex(b[i + 2]) { out.append(h << 4 | l); i += 3; continue }
            }
            out.append(b[i]); i += 1
        }
        return Data(out)
    }

    /// `Name <addr>` → (name, addr); a bare address → (nil, addr). Encoded words (`=?…?=`) are not decoded: such a name is dropped.
    static func nameAndAddress(_ s: String) -> (String?, String)? {
        if let lt = s.lastIndex(of: "<"), let gt = s.lastIndex(of: ">"), lt < gt {
            let addr = s[s.index(after: lt)..<gt].trimmingCharacters(in: .whitespaces).lowercased()
            var name = s[..<lt].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            if name.contains("=?") || name.isEmpty || name.lowercased() == addr { name = "" }
            return (name.isEmpty ? nil : name, addr)
        }
        let a = s.trimmingCharacters(in: .whitespaces).lowercased()
        return a.contains("@") ? (nil, a) : nil
    }

    /// One XMPP message stanza of a saved conversation.
    struct Stanza {
        var from = "", fromResource = "", to = "", type = "", jid = "", fromName = ""
        var body: String?
        var ms: Int64?
        var gap = false, roomInvite = false, vav = false
    }

    final class ConversationParser: NSObject, XMLParserDelegate {
        var stanzas: [Stanza] = []
        private var depth = 0, cur: Stanza?, inBody = false, text = ""
        static func bare(_ s: String) -> (String, String) {
            guard let slash = s.firstIndex(of: "/") else { return (s.lowercased(), "") }
            return (s[..<slash].lowercased(), String(s[s.index(after: slash)...]))
        }
        func parser(_ p: XMLParser, didStartElement name: String, namespaceURI ns: String?, qualifiedName q: String?, attributes a: [String: String] = [:]) {
            depth += 1
            if depth == 2, name == "message" {
                var s = Stanza()
                (s.from, s.fromResource) = Self.bare(a["from"] ?? "")
                s.to = Self.bare(a["to"] ?? "").0
                s.type = a["type"] ?? ""
                s.jid = Self.bare(a["jid"] ?? "").0
                s.fromName = a.first { $0.key.hasSuffix("from-name") }?.value ?? ""
                cur = s
            } else if depth == 3, cur != nil {
                switch (name, ns ?? "") {
                case ("body", "jabber:client"): inBody = true; text = ""
                case ("time", "google:timestamp"): cur!.ms = a["ms"].flatMap { Int64($0) }
                case ("gap", _): cur!.gap = true
                case ("x", "http://jabber.org/protocol/muc#user"): cur!.roomInvite = true
                case ("invitation", "google:vav"): cur!.vav = true
                default: break
                }
            }
        }
        func parser(_ p: XMLParser, foundCharacters s: String) { if inBody { text += s } }
        func parser(_ p: XMLParser, didEndElement name: String, namespaceURI ns: String?, qualifiedName q: String?) {
            if depth == 3, inBody, name == "body" { cur?.body = text; inBody = false }
            if depth == 2, name == "message", let c = cur { stanzas.append(c); cur = nil }
            depth -= 1
        }
    }

    static func parseConversation(_ xml: Data) -> [Stanza]? {
        let p = XMLParser(data: xml)
        p.shouldProcessNamespaces = true
        let d = ConversationParser()
        p.delegate = d
        return p.parse() ? d.stanzas : nil
    }

    public static func iso(_ ms: Int64) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }

    static func cleanBody(_ s: String?) -> String {
        (s ?? "").replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func importMbox(at mbox: URL, into db: Database, origin: String? = nil, me meList: [String],
                                  dryRun: Bool = false, ledger: URL? = nil, allowIncomplete: Bool = false) throws -> GoogleChatImportReport {
        guard !meList.isEmpty else { throw ArchiveError("the mbox does not say whose it is: pass --me <your address>") }
        let (sha, bytes) = try Hashing.sha256Hex(ofFile: mbox)
        let (done, key) = try earlierImport(db, key: "gchat-mbox:" + sha, ledger: ledger, me: meList)
        if let done { return done }
        let entries = mailEntries(try Data(contentsOf: mbox))
        guard !entries.isEmpty else { throw ArchiveError("no mail entries in \(mbox.path)") }

        // Pass 1: parse every entry; learn the owner's Google+ ids, room members and display names.
        var me = Set(meList.map { $0.lowercased() })
        var parsed: [(entry: MailEntry, hasXML: Bool, stanzas: [Stanza]?)] = []
        var names: [String: String] = [:]
        var roomMembers: [String: Set<String>] = [:]
        var senders = Set<String>(), present = Set<String>()
        var direct: [(from: String, to: String)] = []
        for e in entries {
            guard let x = xmlPart(headers: e.headers, body: e.body) else { parsed.append((e, false, nil)); continue }
            let st = parseConversation(x)
            parsed.append((e, true, st))
            if st == nil { continue }
            for h in ["from", "to"] {
                if let v = header(e.headers, h) {
                    for part in v.split(separator: ",") { if let (n, a) = nameAndAddress(String(part)), let n, names[a] == nil { names[a] = n } }
                }
            }
            for s in st! {
                if s.type == "groupchat" { if !s.jid.isEmpty, !s.fromResource.isEmpty { roomMembers[s.from, default: []].insert(s.jid) } }
                else { direct.append((s.from, s.to)) }
                senders.insert(s.from)
                present.formUnion([s.from, s.to, s.jid])
                if !s.fromName.isEmpty, names[s.from] == nil { names[s.from] = s.fromName }
            }
        }
        try requirePresent(meList, in: present)
        let inferred = ownPlusIDs(direct: direct, given: me, senders: senders)
        me.formUnion(inferred)
        for a in me { names[a] = nil }

        var out = [ledgerHeader]
        var stats = GoogleChatImportStats()
        var report: GoogleChatImportReport!
        do {
            try db.transaction {
                let ins = try db.prepare("INSERT INTO source(kind, path, sha256, bytes, imported_at, stats_json) VALUES (?,?,?,?,?,NULL)")
                ins.bind(1, mboxKind).bind(2, origin ?? mbox.path).bind(3, key).bind(4, bytes).bind(5, Int64(Date().timeIntervalSince1970))
                try ins.run()
                let sid = db.lastInsertRowID
                let threadsBefore = try db.scalarInt("SELECT coalesce(max(id), 0) FROM thread")
                let writer = try ArchiveWriter(db: db, sourceID: sid, sourceKind: mboxKind, sourceTier: SourceTier.other)
                configure(writer)
                var seen = Set<String>()
                var people = Set<String>()
                var touched: [Int64: (group: Bool, external: String?)] = [:]
                var named = Set<String>()
                for (e, hasXML, st) in parsed {
                    stats.entries += 1
                    let entry = "mbox#\(e.index)"
                    guard hasXML else {
                        stats.emailsLeftOut += 1
                        let from = header(e.headers, "from").flatMap { nameAndAddress($0)?.1 } ?? ""
                        out.append([entry, "", "", "", from.isEmpty ? "" : (me.contains(from) ? "out" : "in"), "left-out-email", "", "", ""].joined(separator: "\t"))
                        continue
                    }
                    guard let st else {
                        stats.unreadable += 1
                        out.append([entry, "", "", "", "", "left-out-unreadable-xml", "", "", ""].joined(separator: "\t")); continue
                    }
                    for s in st {
                        stats.messages += 1
                        let text = cleanBody(s.body)
                        let ms = s.ms ?? Int64.min
                        // The conversation and the sender are part of the key: a key match holds the message wherever it sits.
                        let who = s.type == "groupchat" ? "\(s.from):\(s.jid)" : "\(s.from):\(s.to)"
                        let skey = "gchat:\(ms):\(who):" + String(UInt64(bitPattern: Hashing.fnv1a(text)), radix: 16)
                        let outgoing = s.type == "groupchat" ? me.contains(s.jid) : me.contains(s.from)
                        func log(_ decision: String, archive: Int64? = nil, thread: Int64? = nil, written: Int64? = nil) {
                            out.append(ledgerRow(entry, skey, ms == Int64.min ? nil : ms, outgoing: outgoing, decision, [archive, thread, written]))
                        }
                        if s.gap { stats.leftOutGap += 1; log("left-out-gap"); continue }
                        if ms == Int64.min { stats.leftOutNoDate += 1; log("left-out-no-date"); continue }
                        var rec = MessageRecord(participants: [], sender: nil, tsMs: ms, isFromMe: outgoing, service: service, body: text, sourceKey: skey)
                        writer.threadKey = nil
                        var isGroup = false, external: String? = nil
                        if s.type == "groupchat" {
                            if s.fromResource.isEmpty || s.roomInvite { stats.leftOutRoomNotice += 1; log("left-out-room-notice"); continue }
                            if text.isEmpty { stats.leftOutEmpty += 1; log("left-out-empty"); continue }
                            guard !s.jid.isEmpty else { stats.leftOutNotMine += 1; log("left-out-sender-unknown"); continue }
                            let members = (roomMembers[s.from] ?? []).subtracting(me).sorted()
                            rec.participantHandles = members.map { ServiceHandle.gchat(address: $0) }
                            if !outgoing { rec.senderHandle = ServiceHandle.gchat(address: s.jid) }
                            writer.threadKey = "gchat-room:" + s.from
                            writer.threadKeyIsGroup = true
                            isGroup = true; external = s.from
                        } else {
                            let other: String
                            if me.contains(s.from) { other = s.to } else if me.contains(s.to) { other = s.from }
                            else { stats.leftOutNotMine += 1; log("left-out-not-mine"); continue }
                            if other.isEmpty || me.contains(other) { stats.leftOutNotMine += 1; log("left-out-not-mine"); continue }
                            if text.isEmpty { stats.leftOutEmpty += 1; log("left-out-empty"); continue }
                            rec.participantHandles = [ServiceHandle.gchat(address: other)]
                            if !outgoing { rec.senderHandle = ServiceHandle.gchat(address: other) }
                        }
                        if s.vav { rec.kind = "system"; rec.note = text; rec.body = nil }
                        let dupKey = "\(s.from)|\(s.to)|\(s.jid)|\(ms)|\(text)"
                        if !seen.insert(dupKey).inserted { stats.repeatsInFile += 1; log("left-out-repeat-in-file"); continue }
                        writer.matchRequiresSameSender = isGroup
                        switch try writer.add(rec) {
                        case .inserted:
                            stats.inserted += 1
                            if rec.kind == "system" { stats.system += 1 }
                            stats.firstTsMs = min(stats.firstTsMs ?? ms, ms); stats.lastTsMs = max(stats.lastTsMs ?? ms, ms)
                            for h in rec.participantHandles { people.insert(h.normalized) }
                            touched[writer.lastThreadID] = (isGroup, external)
                            log("new", thread: writer.lastThreadID, written: writer.lastMessageID)
                        case .duplicate:
                            stats.heldMatches += 1
                            log("held-match", archive: writer.lastHeldID, thread: writer.lastThreadID)
                        }
                        for h in rec.participantHandles + [rec.senderHandle].compactMap({ $0 }) where !named.contains(h.normalized) {
                            named.insert(h.normalized)
                            if let n = names[String(h.normalized.dropFirst(6))] {
                                try writer.noteName(service: h, name: n, origin: nameOrigin, priority: ContactPriority.androidXML)
                            }
                        }
                    }
                }
                stats.people = people.count
                stats.owner = me.sorted()
                stats.threadsNew = try markThreads(db, touched, after: threadsBefore)
                if !dryRun, !allowIncomplete { try requireComplete(stats) }
                try finish(db, sid: sid, stats: stats, ledger: out)
                report = GoogleChatImportReport(status: dryRun ? .dryRun : .imported, sourceID: sid, stats: stats, me: me.sorted(),
                                                inferred: inferred.sorted())
                if dryRun { throw DryRunRollback() }
            }
        } catch is DryRunRollback {}
        if let ledger {
            if dryRun { try ImportLedger.publish(out.joined(separator: "\n") + "\n", to: ledger) }
            else if let body = try ImportLedger.load(db, sourceID: report.sourceID) { try ImportLedger.publish(body, to: ledger) }
        }
        return report
    }

    // MARK: Google Chat Takeout

    struct TUser: Decodable { var name: String?; var email: String?; var user_type: String? }
    struct TFile: Decodable { var original_name: String?; var export_name: String? }
    struct TVersion: Decodable { var created_date: String? }
    struct TEmoji: Decodable { var unicode: String? }
    struct TReaction: Decodable { var emoji: TEmoji?; var reactor_emails: [String]? }
    struct TQuote: Decodable { var creator: TUser?; var text: String? }
    struct TCall: Decodable { var call_status: String? }
    struct TGsuite: Decodable { var call_data: TCall? }
    struct TAnnotation: Decodable { var gsuite_integration_metadata: TGsuite? }
    struct TMessage: Decodable {
        var creator: TUser?; var created_date: String?; var updated_date: String?; var text: String?; var message_id: String?
        var attached_files: [TFile]?; var reactions: [TReaction]?; var previous_message_versions: [TVersion]?
        var quoted_message_metadata: TQuote?; var annotations: [TAnnotation]?
    }
    struct TMessages: Decodable { var messages: [TMessage]? }
    struct TGroup: Decodable { var name: String?; var members: [TUser]? }
    struct TUserInfo: Decodable { var user: TUser? }

    /// "Saturday, February 3, 2001 at 4:05:06 PM UTC" (newer exports put a narrow no-break space before AM/PM).
    static func takeoutDate(_ s: String?) -> Int64? {
        guard var s else { return nil }
        s = s.replacingOccurrences(of: "\u{202F}", with: " ").replacingOccurrences(of: "\u{00A0}", with: " ")
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "EEEE, MMMM d, yyyy 'at' h:mm:ss a 'UTC'"
        return f.date(from: s).map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }
    }

    /// The file name Takeout gave the nth (0-based) use of `exportName` in one conversation folder.
    static func exportFileName(_ exportName: String, occurrence: Int) -> String {
        let name = exportName.replacingOccurrences(of: ":", with: "_").replacingOccurrences(of: "/", with: "_")
        guard occurrence > 0 else { return name }
        let ext = (name as NSString).pathExtension
        let stem = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
        return stem + "(\(occurrence))" + (ext.isEmpty ? "" : "." + ext)
    }

    static func mime(_ name: String) -> String? {
        switch (name as NSString).pathExtension.lowercased() {
        case "png": return "image/png"; case "jpg", "jpeg": return "image/jpeg"; case "gif": return "image/gif"; case "pdf": return "application/pdf"
        case "mp4": return "video/mp4"; case "mov": return "video/quicktime"; case "heic": return "image/heic"; case "webp": return "image/webp"
        default: return nil
        }
    }

    /// `folder` is the export's `Google Chat` folder (or the `Takeout` folder above it).
    public static func importTakeout(at folder: URL, into db: Database, root: ArchiveRoot, origin: String? = nil, me meList: [String] = [],
                                     dryRun: Bool = false, ledger: URL? = nil, allowIncomplete: Bool = false) throws -> GoogleChatImportReport {
        let fm = FileManager.default
        var base = folder
        if fm.fileExists(atPath: base.appendingPathComponent("Google Chat/Groups").path) { base = base.appendingPathComponent("Google Chat") }
        let groupsDir = base.appendingPathComponent("Groups")
        guard fm.fileExists(atPath: groupsDir.path) else { throw ArchiveError("no Groups folder under \(base.path) (expected Takeout's Google Chat folder)") }
        var files: [URL] = []
        if let e = fm.enumerator(at: base, includingPropertiesForKeys: [.isRegularFileKey]) {
            for case let f as URL in e where (try? f.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { files.append(f) }
        }
        let basePath = base.standardizedFileURL.path + "/"
        func rel(_ f: URL) -> String { String(f.standardizedFileURL.path.dropFirst(basePath.count)).precomposedStringWithCanonicalMapping }
        files.sort { rel($0) < rel($1) }
        var listing = "", bytes: Int64 = 0
        for f in files { let (h, n) = try Hashing.sha256Hex(ofFile: f); listing += "\(rel(f))\t\(h)\n"; bytes += n }
        let content = "google-chat-takeout:" + String(UInt64(bitPattern: Hashing.fnv1a(listing)), radix: 16) + "/\(files.count)"
        let (done, key) = try earlierImport(db, key: content, ledger: ledger, me: meList)
        if let done { return done }

        var me = Set(meList.map { $0.lowercased() })
        let users = (try? fm.contentsOfDirectory(at: base.appendingPathComponent("Users"), includingPropertiesForKeys: nil)) ?? []
        for u in users {
            if let d = try? Data(contentsOf: u.appendingPathComponent("user_info.json")),
               let info = try? JSONDecoder().decode(TUserInfo.self, from: d), let e = info.user?.email { me.insert(e.lowercased()) }
        }
        guard !me.isEmpty else { throw ArchiveError("no Users/*/user_info.json says whose export this is: pass --me <your address>") }
        // A folder that cannot be listed stops the import: it must never read as an export with nothing in it.
        let groups = try fm.contentsOfDirectory(at: groupsDir, includingPropertiesForKeys: [.isDirectoryKey])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        var out = [ledgerHeader]
        var stats = GoogleChatImportStats()
        var report: GoogleChatImportReport!
        let store = MediaStore(root: root)
        var published: [URL] = []          // media files this run created
        do {
            try db.transaction {
                let ins = try db.prepare("INSERT INTO source(kind, path, sha256, bytes, imported_at, stats_json) VALUES (?,?,?,?,?,NULL)")
                ins.bind(1, takeoutKind).bind(2, origin ?? folder.path).bind(3, key).bind(4, bytes).bind(5, Int64(Date().timeIntervalSince1970))
                try ins.run()
                let sid = db.lastInsertRowID
                let threadsBefore = try db.scalarInt("SELECT coalesce(max(id), 0) FROM thread")
                let writer = try ArchiveWriter(db: db, sourceID: sid, sourceKind: takeoutKind, sourceTier: SourceTier.other)
                configure(writer)
                var people = Set<String>()
                var present = me
                var pending: [(url: URL, mime: String?, name: String, sha: String, path: String)] = []   // blobs of rows written
                var newBlobs = Set<String>()
                var touched: [Int64: (group: Bool, external: String?)] = [:]
                for g in groups {
                    let gid = g.lastPathComponent
                    let entry = gid
                    stats.entries += 1
                    guard let gd = try? Data(contentsOf: g.appendingPathComponent("group_info.json")),
                          let info = try? JSONDecoder().decode(TGroup.self, from: gd),
                          let members = info.members, !members.isEmpty,
                          let md = try? Data(contentsOf: g.appendingPathComponent("messages.json")),
                          let msgs = (try? JSONDecoder().decode(TMessages.self, from: md))?.messages else {
                        stats.unreadable += 1
                        out.append([entry, "", "", "", "", "left-out-unreadable-json", "", "", ""].joined(separator: "\t")); continue
                    }
                    let isSpace = gid.hasPrefix("Space ")
                    let id = String(gid.split(separator: " ", maxSplits: 1).last ?? Substring(gid))
                    present.formUnion(members.compactMap { $0.email?.lowercased() })
                    present.formUnion(msgs.compactMap { $0.creator?.email?.lowercased() })
                    // A direct conversation the owner is not in, or whose members are all the owner, means an owner address is
                    // wrong (another person's was given) or one nobody named.
                    let emails = Set(members.compactMap { $0.email?.lowercased() })
                    if !isSpace, emails.isDisjoint(with: me) || (emails.count > 1 && emails.isSubset(of: me)) {
                        for m in msgs {
                            stats.messages += 1; stats.leftOutNotMine += 1
                            out.append([entry, takeoutKey(m, in: gid) ?? "", "", "", "", "left-out-not-mine", "", "", ""].joined(separator: "\t"))
                        }
                        continue
                    }
                    let others = members.filter { !me.contains(($0.email ?? "").lowercased()) }
                    let humans = others.filter { $0.user_type != "Bot" }
                    let deleted = ServiceHandle(kind: .gchatUser, normalized: "gchat:deleted:" + id, raw: "Deleted User")
                    func handle(_ u: TUser?) -> ServiceHandle? {
                        guard let u, u.user_type != "Bot" else { return nil }
                        if let e = u.email, !e.isEmpty { return ServiceHandle.gchat(address: e.lowercased()) }
                        return isSpace ? nil : deleted
                    }
                    var participants = humans.compactMap { handle($0) }
                    if !isSpace, participants.isEmpty, !others.isEmpty || msgs.contains(where: { $0.creator?.user_type == "Bot" }) {
                        // A conversation with a bot only: left out whole.
                        for m in msgs { stats.messages += 1; stats.leftOutBot += 1
                            out.append([entry, takeoutKey(m, in: gid) ?? "", "", "", "in", "left-out-bot", "", "", ""].joined(separator: "\t")) }
                        continue
                    }
                    var deletedSeen = false
                    for m in msgs where m.creator?.user_type != "Bot" && m.creator?.email == nil { deletedSeen = true }
                    if !isSpace, participants.isEmpty, deletedSeen { participants = [deleted] }
                    for m in msgs {
                        if let h = handle(m.creator), !participants.contains(where: { $0.normalized == h.normalized }),
                           !me.contains((m.creator?.email ?? "").lowercased()) { participants.append(h) }
                    }
                    for u in humans { if let h = handle(u), let n = u.name, !n.isEmpty, h.normalized != deleted.normalized {
                        try writer.noteName(service: h, name: n, origin: nameOrigin, priority: ContactPriority.androidXML) } }
                    var used: [String: Int] = [:]
                    let listingHere = Dictionary(try fm.contentsOfDirectory(atPath: g.path).map { ($0.precomposedStringWithCanonicalMapping, $0) },
                                                 uniquingKeysWith: { a, _ in a })
                    for m in msgs {
                        stats.messages += 1
                        let skey = takeoutKey(m, in: gid)
                        let outgoing = me.contains((m.creator?.email ?? "").lowercased())
                        let ts = takeoutDate(m.created_date) ?? takeoutDate(m.previous_message_versions?.first?.created_date) ?? takeoutDate(m.updated_date)
                        func log(_ decision: String, archive: Int64? = nil, thread: Int64? = nil, written: Int64? = nil) {
                            out.append(ledgerRow(entry, skey ?? "", ts, outgoing: outgoing, decision, [archive, thread, written]))
                        }
                        // Files are numbered per folder in message order, so count every use before any decision.
                        var fileNames: [(original: String, onDisk: String?)] = []
                        for f in m.attached_files ?? [] {
                            let en = f.export_name ?? ("File-" + (f.original_name ?? ""))
                            let k = en.precomposedStringWithCanonicalMapping
                            let nth = used[k, default: 0]; used[k] = nth + 1
                            let want = exportFileName(k, occurrence: nth).precomposedStringWithCanonicalMapping
                            fileNames.append((f.original_name ?? en, listingHere[want]))
                        }
                        if m.creator?.user_type == "Bot" { stats.leftOutBot += 1; log("left-out-bot"); continue }
                        guard let ts else { stats.leftOutNoDate += 1; log("left-out-no-date"); continue }
                        var text = cleanBody(m.text)
                        if let q = m.quoted_message_metadata, let qt = q.text, !qt.isEmpty {
                            let who = q.creator?.name.map { $0 + ": " } ?? ""
                            text = "> " + who + qt.replacingOccurrences(of: "\n", with: "\n> ") + (text.isEmpty ? "" : "\n" + text)
                        }
                        var atts: [AttachmentRecord] = []
                        var blobs: [(url: URL, mime: String?, name: String, sha: String, path: String, bytes: Int, new: Bool)] = []
                        var missing: [String] = []
                        for f in fileNames {
                            guard let disk = f.onDisk else { missing.append(f.original); continue }
                            let url = g.appendingPathComponent(disk)
                            let data = try Data(contentsOf: url)
                            let mt = mime(f.original)
                            let sha = data.withUnsafeBytes { Hashing.sha256Hex($0) }
                            let existing = writer.existingMediaPath(sha256: sha)
                            let rp = existing ?? store.relativePath(sha256: sha, ext: MediaStore.fileExtension(mime: mt, filename: f.original))
                            blobs.append((url, mt, f.original, sha, rp, data.count, existing == nil))
                            atts.append(AttachmentRecord(mime: mt, filename: f.original, sha256: sha, relativePath: rp, bytes: data.count))
                        }
                        if !missing.isEmpty {
                            stats.attachmentsMissing += missing.count
                            text += (text.isEmpty ? "" : "\n") + missing.map { "[file not in the export: \($0)]" }.joined(separator: "\n")
                        }
                        let call = m.annotations?.contains { $0.gsuite_integration_metadata?.call_data != nil } == true
                        var rec = MessageRecord(participants: [], sender: nil, tsMs: ts, isFromMe: outgoing, service: service,
                                                body: text.isEmpty ? nil : text, sourceKey: skey, attachments: atts)
                        if text.isEmpty, atts.isEmpty {
                            if call { rec.kind = "call"; rec.note = "Google Chat call" }
                            else { stats.leftOutEmpty += 1; log("left-out-empty"); continue }
                        }
                        rec.participantHandles = participants
                        if !outgoing { rec.senderHandle = handle(m.creator) ?? deleted }
                        for r in m.reactions ?? [] {
                            guard let e = r.emoji?.unicode, !e.isEmpty else { continue }
                            for who in r.reactor_emails ?? [] {
                                let mine = me.contains(who.lowercased())
                                rec.reactions.append(ReactionRecord(emoji: e, actor: mine ? nil : ServiceHandle.gchat(address: who.lowercased()), byMe: mine))
                            }
                        }
                        if isSpace { writer.threadKey = "gchat-space:" + id; writer.threadKeyIsGroup = true } else { writer.threadKey = nil }
                        writer.matchRequiresSameSender = isSpace || participants.count > 1
                        switch try writer.add(rec) {
                        case .inserted:
                            stats.inserted += 1
                            if rec.kind != nil { stats.system += 1 }
                            stats.reactions += rec.reactions.count
                            stats.attachments += atts.count
                            for b in blobs {
                                pending.append((b.url, b.mime, b.name, b.sha, b.path))
                                if b.new, newBlobs.insert(b.sha).inserted { stats.mediaNewFiles += 1; stats.mediaNewBytes += b.bytes }
                            }
                            stats.firstTsMs = min(stats.firstTsMs ?? ts, ts); stats.lastTsMs = max(stats.lastTsMs ?? ts, ts)
                            for h in participants { people.insert(h.normalized) }
                            touched[writer.lastThreadID] = (isSpace, isSpace ? id : nil)
                            log("new", thread: writer.lastThreadID, written: writer.lastMessageID)
                        case .duplicate:
                            stats.heldMatches += 1
                            if writer.lastHeldLacksFiles { stats.heldLacksFiles += 1 }
                            log(writer.lastHeldLacksFiles ? "held-match-lacks-files" : "held-match", archive: writer.lastHeldID, thread: writer.lastThreadID)
                        }
                    }
                }
                stats.people = people.count
                stats.owner = me.sorted()
                stats.threadsNew = try markThreads(db, touched, after: threadsBefore)
                try requirePresent(meList, in: present)
                if !dryRun {
                    if !allowIncomplete { try requireComplete(stats) }
                    // Only now, with every row decided: nothing held or refused leaves a file behind.
                    for p in pending {
                        let data = try Data(contentsOf: p.url)
                        let stored = try data.withUnsafeBytes { try store.store($0, mime: p.mime, filename: p.name, lookup: { _ in p.path }) }
                        if stored.wasNew { published.append(root.resolve(relativePath: stored.relativePath)) }
                        guard stored.sha256 == p.sha else { throw ArchiveError("\(p.url.lastPathComponent) changed while it was being imported") }
                    }
                }
                try finish(db, sid: sid, stats: stats, ledger: out)
                report = GoogleChatImportReport(status: dryRun ? .dryRun : .imported, sourceID: sid, stats: stats, me: me.sorted())
                if dryRun { throw DryRunRollback() }
            }
        } catch is DryRunRollback {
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

    // MARK: shared

    /// Two different keys of one format are two different messages, however close their clocks and alike their words.
    static let distinctKeyPrefixes = ["gchat:", "gchat-takeout:"]

    /// Held rows are never written, an existing row holds one message of a run, and never one with a file it does not have.
    static func configure(_ writer: ArchiveWriter) {
        writer.holdMatches = true
        writer.holdOnce = true
        writer.matchRequiresAttachments = true
        writer.distinctKeyPrefixes = distinctKeyPrefixes
    }

    /// The conversation folder is part of the key, so an id is only ever the same message inside its own conversation. nil when
    /// the export gives the message no id: such a row is only ever matched by thread, direction, time and text.
    static func takeoutKey(_ m: TMessage, in conversation: String) -> String? {
        m.message_id.flatMap { $0.isEmpty ? nil : "gchat-takeout:\(conversation):\($0)" }
    }

    /// Hangouts gave the owner a different Google+ id with each contact. Such an id only ever receives, from someone the owner is known
    /// to talk with under an address the caller named; anything else may be a third person's id.
    static func ownPlusIDs(direct: [(from: String, to: String)], given: Set<String>, senders: Set<String>) -> Set<String> {
        var partners = Set<String>()
        for s in direct {
            if given.contains(s.from) { partners.insert(s.to) } else if given.contains(s.to) { partners.insert(s.from) }
        }
        var own = Set<String>()
        for s in direct where !given.contains(s.from) && partners.contains(s.from) && s.to.hasSuffix("@public.talk.google.com") && !senders.contains(s.to) {
            own.insert(s.to)
        }
        return own.subtracting(given)
    }

    static func requirePresent(_ me: [String], in present: Set<String>) throws {
        let absent = me.map { $0.lowercased() }.filter { !present.contains($0) }
        guard absent.isEmpty else {
            throw ArchiveError("nobody in this export is \(absent.joined(separator: ", ")): check --me. Nothing was written.")
        }
    }

    static func requireComplete(_ stats: GoogleChatImportStats) throws {
        guard stats.incomplete else { return }
        throw ArchiveError("""
            \(stats.unreadable) unreadable and \(stats.leftOutNotMine) neither from nor to you. Nothing was written. --dry-run --ledger lists them; \
            check --me, or pass --allow-incomplete to import the rest.
            """)
    }

    /// The earlier import of this export, if it is final. Otherwise the key the new source row takes: the content key, numbered
    /// when an incomplete import is being read again (what it wrote is held by the duplicate rule).
    static func earlierImport(_ db: Database, key: String, ledger: URL?, me: [String]) throws -> (done: GoogleChatImportReport?, key: String) {
        let seen = try db.prepare("SELECT id, stats_json, (SELECT count(*) FROM source WHERE sha256 = ?1 OR sha256 LIKE ?1 || '#%') "
                                  + "FROM source WHERE sha256 = ?1 OR sha256 LIKE ?1 || '#%' ORDER BY id DESC LIMIT 1")
        seen.bind(1, key)
        defer { seen.reset() }
        guard try seen.step() else { return (nil, key) }
        let id = seen.int(0), count = seen.int(2)
        let s = seen.string(1).flatMap { try? JSONDecoder().decode(GoogleChatImportStats.self, from: Data($0.utf8)) } ?? GoogleChatImportStats()
        if let owner = s.owner {
            let other = me.map { $0.lowercased() }.filter { !owner.contains($0) }
            guard other.isEmpty else {
                throw ArchiveError("this export was imported (source \(id)) as \(owner.joined(separator: ", ")), not \(other.joined(separator: ", ")). "
                                   + "Nothing was changed; to import it for another owner, restore the backup taken before that import.")
            }
        }
        if s.incomplete { return (nil, "\(key)#\(count + 1)") }
        if let ledger, let body = try ImportLedger.load(db, sourceID: id) { try ImportLedger.publish(body, to: ledger) }
        return (GoogleChatImportReport(status: .alreadyImported, sourceID: id, stats: s, me: s.owner ?? me), key)
    }

    /// Threads this run created get the service, origin and (groups) the room or space id, as the other service importers do.
    static func markThreads(_ db: Database, _ touched: [Int64: (group: Bool, external: String?)], after: Int64) throws -> Int {
        let up = try db.prepare("UPDATE thread SET service = ?, origin = ?, external_id = ? WHERE id = ? AND id > ?")
        var n = 0
        for (t, v) in touched where t > after {
            up.bind(1, service).bind(2, v.group ? "group" : "dm").bind(3, v.external).bind(4, t).bind(5, after)
            try up.run(); n += 1
        }
        return n
    }

    static func finish(_ db: Database, sid: Int64, stats: GoogleChatImportStats, ledger: [String]) throws {
        let st = try db.prepare("UPDATE source SET stats_json = ? WHERE id = ?")
        st.bind(1, String(decoding: try JSONEncoder().encode(stats), as: UTF8.self)).bind(2, sid)
        try st.run()
        try ImportLedger.save(db, sourceID: sid, body: ledger.joined(separator: "\n") + "\n")
    }
}
