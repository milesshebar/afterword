import Foundation

public struct XImportStats: Codable, Equatable, Sendable {
    public var conversations = 0           // direct conversations read
    public var groups = 0                  // group conversations read
    public var unreadable = 0              // a conversation or file that does not parse, or a direct conversation with no other member
    public var messages = 0                // events read (messages and group events)
    public var inserted = 0
    public var system = 0                  // of inserted: group events (joins, leaves, renames)
    public var heldMatches = 0             // a row matching it already in the archive (an earlier export): not written
    public var leftOutEmpty = 0            // no text and nothing attached
    public var leftOutNotMine = 0          // a direct conversation the owner is not in, or a sender who is not a member
    public var leftOutNoDate = 0
    public var leftOutUnknown = 0          // an event of a kind this importer does not know
    public var edited = 0                  // of inserted: messages with an edit history (the current text is kept)
    public var reactions = 0
    public var attachments = 0
    public var attachmentsMissing = 0      // a media link whose file is not in the export (the link is kept in the body)
    public var mediaNewFiles = 0
    public var mediaNewBytes = 0
    public var threadsNew = 0
    public var people = 0                  // distinct other people written
    public var named = 0                   // of people: with a screen name from the export
    public var firstTsMs: Int64?, lastTsMs: Int64?
    public var owner: String?              // the account id this import was read as
    /// Something that should have been read was not: a later run reads the export again.
    public var incomplete: Bool { unreadable > 0 || leftOutNotMine > 0 || leftOutUnknown > 0 }
    public init() {}
}

public struct XImportReport: Sendable {
    public enum Status: Sendable { case imported, alreadyImported, dryRun }
    public var status: Status
    public var sourceID: Int64
    public var stats: XImportStats
    public var owner: String
    public var ownerName: String? = nil
}

/// Direct messages from an X (formerly Twitter) account archive ("Download an archive of your data"): the unzipped folder, or its
/// `data` folder. Read:
///
/// - `data/account.js`: the owner (`accountId`, `username`); their messages are the owner's and get no handle.
/// - `data/direct-messages.js` and `data/direct-messages-group.js` (and any `-partN.js`): `window.YTD.<name>.partN = [ … ]`, one
///   `dmConversation` per conversation, its events newest first. A direct conversation's id is the two account ids joined by `-`;
///   a group's is its own number. `messageCreate` is a message (`text`, `createdAt` ISO 8601 UTC, `senderId`, `reactions`, `urls`,
///   `mediaUrls`); `joinConversation`, `participantsJoin`, `participantsLeave` and `conversationNameUpdate` are group events, written
///   as system lines. Any other event stops the import (counted and ledgered) unless the caller allows it.
/// - `data/direct_messages_media/` and `data/direct_messages_group_media/`: a message's photo or video as `<message id>-<the
///   media URL's file name>`, stored in the media store. The message's own `pic.twitter.com` link to it is taken out of the text;
///   a media link whose file is not there stays in the text and is counted.
/// - `data/tweets.js` (and parts), for names only: the export names nobody but the owner, but the owner's tweets carry the screen
///   name (and display name) of everyone they mention or reply to, by account id. Nothing of the tweets themselves is written.
///
/// People are `x:<account id>` handles (kind `x-user`), the raw spelling `@<screen name>` where the tweets give one, else
/// `X user <id>`; a display name seen there is noted as a name (origin `x-export`). Nobody is joined to an existing person: that
/// is left to the people view. A direct conversation is the other account's 1:1 thread; a group is its own group thread
/// (`x-group:<id>`, members = every account the export lists in it, titled by its last name change). Text: the HTML entities X
/// writes (`&amp;`, `&lt;`, `&gt;`) are decoded and each `t.co` link is replaced by the address it stands for. Reactions keep who
/// reacted. Always add-only, with the writer's duplicate rule on (a message an earlier import holds is not written again). One ledger
/// line per event, stored with the import. Idempotent: the source key is the SHA-256 of the files read, listed with their own
/// SHA-256s.
public enum XImporter {
    public static let kind = "x-archive"
    public static let service = "x"
    public static let nameOrigin = "x-export"
    static let keyPrefix = "x-dm:"
    static let ledgerHeader = "conversation\tsource_key\tts_ms\tts_utc\tdirection\tdecision\tarchive_message_id\tarchive_thread_id\twritten_message_id"

    struct DryRunRollback: Error {}

    /// X's reaction keys as the emoji its apps show. A key not listed is kept as written.
    static let reactionEmoji: [String: String] = [
        "like": "❤️", "funny": "😂", "surprised": "😲", "sad": "😢", "excited": "🔥", "agree": "👍", "disagree": "👎",
    ]

    // MARK: reading the export

    /// The JSON array after `window.YTD.<name>.partN = `.
    static func ytdArray(_ data: Data) -> [Any]? {
        guard let eq = data.firstIndex(of: UInt8(ascii: "=")) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data[data.index(after: eq)...])) as? [Any]
    }

    /// `<base>.js` and `<base>-part1.js`, `<base>-part2.js` …, in that order.
    static func parts(_ dir: URL, _ base: String) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        func partNumber(_ n: String) -> Int? {
            guard n.hasPrefix(base + "-part"), n.hasSuffix(".js") else { return nil }
            return Int(n.dropFirst(base.count + 5).dropLast(3))
        }
        var out: [URL] = []
        if names.contains(base + ".js") { out.append(dir.appendingPathComponent(base + ".js")) }
        for (n, _) in names.compactMap({ n in partNumber(n).map { (n, $0) } }).sorted(by: { $0.1 < $1.1 }) { out.append(dir.appendingPathComponent(n)) }
        return out
    }

    public static func dataFolder(_ folder: URL) -> URL? {
        let fm = FileManager.default
        for d in [folder.appendingPathComponent("data"), folder] where fm.fileExists(atPath: d.appendingPathComponent("account.js").path) {
            return d
        }
        return nil
    }

    /// "2020-10-06T03:03:10.231Z" (older messages ".000Z"; a time without a fraction is read too).
    static func date(_ s: Any?) -> Int64? {
        guard let s = s as? String else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return Int64((d.timeIntervalSince1970 * 1000).rounded()) }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s).map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }
    }

    public static func iso(_ ms: Int64) -> String { GoogleChatImporter.iso(ms) }

    /// X writes `&`, `<` and `>` as HTML entities in message text.
    static func decodeEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        return s.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">").replacingOccurrences(of: "&amp;", with: "&")
    }

    static func string(_ v: Any?) -> String? {
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    /// The account ids the owner's tweets name: id -> (screen name, display name), the most used of each.
    static func namesFromTweets(_ dataDir: URL) -> [String: (screen: String?, name: String?)] {
        var screens: [String: [String: Int]] = [:], names: [String: [String: Int]] = [:]
        func note(_ id: String?, _ screen: String?, _ name: String?) {
            guard let id, !id.isEmpty else { return }
            if let s = screen, !s.isEmpty { screens[id, default: [:]][s, default: 0] += 1 }
            if let n = name?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty { names[id, default: [:]][n, default: 0] += 1 }
        }
        for f in parts(dataDir, "tweets") {
            guard let d = try? Data(contentsOf: f), let rows = ytdArray(d) else { continue }
            for row in rows {
                guard let t = (row as? [String: Any])?["tweet"] as? [String: Any] else { continue }
                if let ents = t["entities"] as? [String: Any], let ms = ents["user_mentions"] as? [[String: Any]] {
                    for m in ms { note(string(m["id_str"]) ?? string(m["id"]), m["screen_name"] as? String, m["name"] as? String) }
                }
                note(string(t["in_reply_to_user_id_str"]), t["in_reply_to_screen_name"] as? String, nil)
            }
        }
        func most(_ c: [String: Int]?) -> String? { c?.max { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }?.key }
        var out: [String: (screen: String?, name: String?)] = [:]
        for id in Set(screens.keys).union(names.keys) { out[id] = (most(screens[id]), most(names[id])) }
        return out
    }

    /// The last path part of a media URL, its query left off: the export names the file `<message id>-<this>`.
    static func mediaFileName(_ url: String) -> String {
        let noQuery: Substring = url.split(separator: "?", omittingEmptySubsequences: false).first ?? Substring(url)
        let last: Substring = noQuery.split(separator: "/").last ?? noQuery
        return String(last)
    }

    struct Conversation { var id: String; var group: Bool; var events: [[String: Any]]; var file: String }

    // MARK: import

    /// `folder` is the unzipped archive (or its `data` folder).
    public static func importArchive(at folder: URL, into db: Database, root: ArchiveRoot, origin: String? = nil,
                                     dryRun: Bool = false, ledger: URL? = nil, allowIncomplete: Bool = false) throws -> XImportReport {
        let fm = FileManager.default
        guard let dataDir = dataFolder(folder) else { throw ArchiveError("no account.js in \(folder.path) or its data folder (expected an unzipped X archive)") }
        guard let accountData = try? Data(contentsOf: dataDir.appendingPathComponent("account.js")),
              let account = (ytdArray(accountData)?.first as? [String: Any])?["account"] as? [String: Any],
              let owner = string(account["accountId"]), !owner.isEmpty else {
            throw ArchiveError("account.js does not say whose archive this is (no accountId)")
        }
        let ownerName = account["username"] as? String

        // Everything read, listed with its SHA-256: the source key.
        let dmFiles = parts(dataDir, "direct-messages"), groupFiles = parts(dataDir, "direct-messages-group")
        guard !dmFiles.isEmpty || !groupFiles.isEmpty else { throw ArchiveError("no direct-messages.js or direct-messages-group.js in \(dataDir.path)") }
        var read = [dataDir.appendingPathComponent("account.js")] + dmFiles + groupFiles + parts(dataDir, "tweets")
        let mediaDirs = ["direct_messages_media", "direct_messages_group_media"]
        var mediaByName: [String: URL] = [:]
        for m in mediaDirs {
            let dir = dataDir.appendingPathComponent(m)
            guard fm.fileExists(atPath: dir.path) else { continue }
            // A media folder that cannot be listed stops the import: it must never read as one with nothing in it.
            for n in try fm.contentsOfDirectory(atPath: dir.path).sorted() where !n.hasPrefix(".") {
                let u = dir.appendingPathComponent(n)
                read.append(u)
                mediaByName[m + "/" + n] = u
            }
        }
        let basePath = dataDir.standardizedFileURL.path + "/"
        var listing = "", bytes: Int64 = 0
        for f in read {
            let (h, n) = try Hashing.sha256Hex(ofFile: f)
            listing += "\(String(f.standardizedFileURL.path.dropFirst(basePath.count)))\t\(h)\n"; bytes += n
        }
        let key = "x-archive:" + Data(listing.utf8).withUnsafeBytes { Hashing.sha256Hex($0) }
        let (done, sourceKey) = try earlierImport(db, key: key, ledger: ledger, owner: owner)
        if let done { return done }

        var out = [ledgerHeader]
        var stats = XImportStats()
        stats.owner = owner
        var conversations: [Conversation] = []
        for (files, group) in [(dmFiles, false), (groupFiles, true)] {
            for f in files {
                guard let d = try? Data(contentsOf: f), let rows = ytdArray(d) else {
                    stats.unreadable += 1
                    out.append([f.lastPathComponent, "", "", "", "", "left-out-unreadable-file", "", "", ""].joined(separator: "\t")); continue
                }
                for row in rows {
                    guard let c = (row as? [String: Any])?["dmConversation"] as? [String: Any], let id = string(c["conversationId"]),
                          let events = c["messages"] as? [[String: Any]] else {
                        stats.unreadable += 1
                        out.append([f.lastPathComponent, "", "", "", "", "left-out-unreadable-conversation", "", "", ""].joined(separator: "\t")); continue
                    }
                    conversations.append(Conversation(id: id, group: group, events: events, file: f.lastPathComponent))
                }
            }
        }
        let names = namesFromTweets(dataDir)
        func handle(_ id: String) -> ServiceHandle { ServiceHandle.x(userID: id, screenName: names[id]?.screen) }

        var report: XImportReport!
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
                var pending: [(url: URL, mime: String?, name: String, sha: String, path: String)] = []
                var newBlobs = Set<String>()
                var touched: [Int64: (group: Bool, external: String?, title: String?)] = [:]

                for c in conversations {
                    if c.group { stats.groups += 1 } else { stats.conversations += 1 }
                    // Members: a direct conversation's two ids; a group's every id it lists (snapshots, joins, senders).
                    var members: [String] = []
                    func addMember(_ id: String?) { if let id, !id.isEmpty, id != owner, !members.contains(id) { members.append(id) } }
                    var title: String?
                    if c.group {
                        for e in c.events.reversed() {
                            for (_, v) in e {
                                guard let v = v as? [String: Any] else { continue }
                                addMember(string(v["initiatingUserId"]))
                                addMember(string(v["senderId"]))
                                for k in ["participantsSnapshot", "userIds"] { for u in (v["\(k)"] as? [Any]) ?? [] { addMember(string(u)) } }
                                if let n = v["name"] as? String, e["conversationNameUpdate"] != nil, !n.isEmpty { title = n }
                            }
                        }
                    } else {
                        let pair = c.id.split(separator: "-").map(String.init)
                        if pair.count != 2 || !pair.contains(owner) || pair[0] == pair[1] {
                            // Not the owner's conversation (or one with nobody else): its messages are not written.
                            let decision = pair.count == 2 && !pair.contains(owner) ? "left-out-not-mine" : "left-out-unreadable-conversation"
                            if decision == "left-out-not-mine" { stats.leftOutNotMine += c.events.count; stats.messages += c.events.count } else { stats.unreadable += 1 }
                            out.append([c.id, "", "", "", "", decision, "", "", ""].joined(separator: "\t"))
                            continue
                        }
                        addMember(pair.first { $0 != owner })
                    }
                    let participants = members.map(handle)
                    // Oldest first; equal times by id.
                    let events = c.events.enumerated().map { (i, e) -> (ts: Int64?, id: String, idx: Int, e: [String: Any]) in
                        let v = e.values.first as? [String: Any]
                        return (date(v?["createdAt"]), string(v?["id"]) ?? "", i, e)
                    }.sorted { a, b in
                        if a.ts != b.ts { return (a.ts ?? .min) < (b.ts ?? .min) }
                        if a.id.count != b.id.count { return a.id.count < b.id.count }
                        if a.id != b.id { return a.id < b.id }
                        return a.idx > b.idx
                    }
                    for (n, ev) in events.enumerated() {
                        stats.messages += 1
                        let e = ev.e
                        let skey = keyPrefix + c.id + ":" + (ev.id.isEmpty ? "event\(n)" : ev.id)
                        var outgoing = false
                        func log(_ decision: String, archive: Int64? = nil, thread: Int64? = nil, written: Int64? = nil) {
                            // Each cell typed on its own: as one literal this is too much for the Linux type checker.
                            let number: String = ev.ts.map { String($0) } ?? ""
                            let time: String = ev.ts.map { iso($0) } ?? ""
                            let direction: String = outgoing ? "out" : "in"
                            let archiveCell: String = archive.map { String($0) } ?? ""
                            let threadCell: String = thread.map { String($0) } ?? ""
                            let writtenCell: String = written.map { String($0) } ?? ""
                            let cells: [String] = [c.id, skey, number, time, direction, decision, archiveCell, threadCell, writtenCell]
                            out.append(cells.joined(separator: "\t"))
                        }
                        guard let ts = ev.ts else { stats.leftOutNoDate += 1; log("left-out-no-date"); continue }
                        var rec: MessageRecord
                        var blobs: [(url: URL, mime: String?, name: String, sha: String, path: String, bytes: Int, new: Bool)] = []
                        if let m = e["messageCreate"] as? [String: Any] {
                            let sender = string(m["senderId"]) ?? ""
                            outgoing = sender == owner
                            if !outgoing, !members.contains(sender) {
                                stats.leftOutNotMine += 1; log("left-out-sender-not-a-member"); continue
                            }
                            var text = decodeEntities(m["text"] as? String ?? "")
                            var atts: [AttachmentRecord] = []
                            var missing: [String] = []
                            let mediaFolder = c.group ? "direct_messages_group_media" : "direct_messages_media"
                            let mediaURLs = (m["mediaUrls"] as? [Any] ?? []).compactMap { $0 as? String }
                            for u in mediaURLs {
                                let fileName = mediaFileName(u)
                                guard let url = mediaByName[mediaFolder + "/" + ev.id + "-" + fileName] else { missing.append(u); continue }
                                let data = try Data(contentsOf: url)
                                let mt = GoogleChatImporter.mime(fileName)
                                let sha = data.withUnsafeBytes { Hashing.sha256Hex($0) }
                                let existing = writer.existingMediaPath(sha256: sha)
                                let rp = existing ?? store.relativePath(sha256: sha, ext: MediaStore.fileExtension(mime: mt, filename: fileName))
                                blobs.append((url, mt, fileName, sha, rp, data.count, existing == nil))
                                atts.append(AttachmentRecord(mime: mt, filename: fileName, sha256: sha, relativePath: rp, bytes: data.count))
                            }
                            // t.co links: the address each stands for; the photo's own link goes when its file is attached.
                            for l in (m["urls"] as? [[String: Any]]) ?? [] {
                                guard let short = l["url"] as? String, !short.isEmpty else { continue }
                                let expanded = (l["expanded"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? short
                                if expanded.contains("/messages/media/"), !atts.isEmpty, missing.isEmpty {
                                    text = text.replacingOccurrences(of: short, with: "")
                                } else {
                                    text = text.replacingOccurrences(of: short, with: expanded)
                                }
                            }
                            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !missing.isEmpty {
                                stats.attachmentsMissing += missing.count
                                text += (text.isEmpty ? "" : "\n") + missing.map { "[media not in the export: \($0)]" }.joined(separator: "\n")
                            }
                            if text.isEmpty, atts.isEmpty { stats.leftOutEmpty += 1; log("left-out-empty"); continue }
                            rec = MessageRecord(participants: [], sender: nil, tsMs: ts, isFromMe: outgoing, service: service,
                                                body: text.isEmpty ? nil : text, sourceKey: skey, attachments: atts)
                            if !outgoing { rec.senderHandle = handle(sender) }
                            for r in (m["reactions"] as? [[String: Any]]) ?? [] {
                                guard let k = r["reactionKey"] as? String, !k.isEmpty else { continue }
                                let emoji = (r["emoji"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? reactionEmoji[k] ?? k
                                let who = string(r["senderId"]) ?? ""
                                let mine = who == owner
                                rec.reactions.append(ReactionRecord(emoji: emoji, actor: mine || who.isEmpty ? nil : handle(who), byMe: mine))
                            }
                            if let h = m["editHistory"] as? [Any], !h.isEmpty { stats.edited += 1 }
                        } else if c.group, let (line, actor) = groupEvent(e, owner: owner) {
                            outgoing = actor == owner
                            rec = MessageRecord(participants: [], sender: nil, tsMs: ts, isFromMe: outgoing, service: service, sourceKey: skey)
                            rec.kind = "system"; rec.note = line
                            if let actor, !outgoing { rec.senderHandle = handle(actor) }
                        } else {
                            stats.leftOutUnknown += 1; log("left-out-unknown-event:" + (e.keys.sorted().first ?? "?")); continue
                        }
                        rec.participantHandles = participants
                        if c.group { writer.threadKey = "x-group:" + c.id; writer.threadKeyIsGroup = true } else { writer.threadKey = nil }
                        writer.matchRequiresSameSender = c.group
                        switch try writer.add(rec) {
                        case .inserted:
                            stats.inserted += 1
                            if rec.kind != nil { stats.system += 1 }
                            stats.reactions += rec.reactions.count
                            stats.attachments += rec.attachments.count
                            for b in blobs {
                                pending.append((b.url, b.mime, b.name, b.sha, b.path))
                                if b.new, newBlobs.insert(b.sha).inserted { stats.mediaNewFiles += 1; stats.mediaNewBytes += b.bytes }
                            }
                            stats.firstTsMs = min(stats.firstTsMs ?? ts, ts); stats.lastTsMs = max(stats.lastTsMs ?? ts, ts)
                            for h in participants { people.insert(h.normalized) }
                            touched[writer.lastThreadID] = (c.group, c.group ? c.id : nil, title)
                            log("new", thread: writer.lastThreadID, written: writer.lastMessageID)
                        case .duplicate:
                            stats.heldMatches += 1
                            log("held-match", archive: writer.lastHeldID, thread: writer.lastThreadID)
                        }
                    }
                }
                // Names: the display name the owner's tweets show for each person written.
                for p in people {
                    let id = String(p.dropFirst(2))
                    if names[id]?.screen != nil { stats.named += 1 }
                    if let n = names[id]?.name { try writer.noteName(service: handle(id), name: n, origin: nameOrigin, priority: ContactPriority.androidXML) }
                }
                stats.people = people.count
                stats.threadsNew = try markThreads(db, touched, after: threadsBefore)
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
                let st = try db.prepare("UPDATE source SET stats_json = ? WHERE id = ?")
                st.bind(1, String(decoding: try JSONEncoder().encode(stats), as: UTF8.self)).bind(2, sid)
                try st.run()
                try ImportLedger.save(db, sourceID: sid, body: out.joined(separator: "\n") + "\n")
                report = XImportReport(status: dryRun ? .dryRun : .imported, sourceID: sid, stats: stats, owner: owner, ownerName: ownerName)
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

    /// A group event as a system line, and the account id of who did it (nil when the export does not say).
    static func groupEvent(_ e: [String: Any], owner: String) -> (String, String?)? {
        func ids(_ v: [String: Any]) -> [String] { ((v["userIds"] as? [Any]) ?? []).compactMap { string($0) } }
        func people(_ n: Int) -> String { "\(n) \(n == 1 ? "person" : "people")" }
        if let v = e["joinConversation"] as? [String: Any] {
            let by = string(v["initiatingUserId"])
            let n = ((v["participantsSnapshot"] as? [Any]) ?? []).count
            let members = n > 0 ? " (\(n) members)" : ""
            return (by == owner ? "Started the group" + members : "Added you to the group" + members, by)
        }
        if let v = e["participantsJoin"] as? [String: Any] {
            let who = ids(v)
            return (who.contains(owner) ? "Added you to the group" : "Added \(people(who.count)) to the group", string(v["initiatingUserId"]))
        }
        if let v = e["participantsLeave"] as? [String: Any] {
            let who = ids(v)
            return who.count == 1 ? ("Left the group", who[0]) : ("\(people(who.count)) left the group", nil)
        }
        if let v = e["conversationNameUpdate"] as? [String: Any] {
            return ("Named the group \u{201C}\(v["name"] as? String ?? "")\u{201D}", string(v["initiatingUserId"]))
        }
        return nil
    }

    static func requireComplete(_ stats: XImportStats) throws {
        guard stats.incomplete else { return }
        throw ArchiveError("""
            \(stats.unreadable) unreadable, \(stats.leftOutNotMine) not yours and \(stats.leftOutUnknown) of an unknown kind. Nothing was written. \
            --dry-run --ledger lists them; pass --allow-incomplete to import the rest.
            """)
    }

    /// The earlier import of this archive, if it is final; otherwise the key the new source row takes (numbered when an incomplete
    /// import is being read again: what it wrote is held by the duplicate rule).
    static func earlierImport(_ db: Database, key: String, ledger: URL?, owner: String) throws -> (done: XImportReport?, key: String) {
        let seen = try db.prepare("SELECT id, stats_json, (SELECT count(*) FROM source WHERE sha256 = ?1 OR sha256 LIKE ?1 || '#%') "
                                  + "FROM source WHERE sha256 = ?1 OR sha256 LIKE ?1 || '#%' ORDER BY id DESC LIMIT 1")
        seen.bind(1, key)
        defer { seen.reset() }
        guard try seen.step() else { return (nil, key) }
        let id = seen.int(0), count = seen.int(2)
        let s = seen.string(1).flatMap { try? JSONDecoder().decode(XImportStats.self, from: Data($0.utf8)) } ?? XImportStats()
        if s.incomplete { return (nil, "\(key)#\(count + 1)") }
        if let ledger, let body = try ImportLedger.load(db, sourceID: id) { try ImportLedger.publish(body, to: ledger) }
        return (XImportReport(status: .alreadyImported, sourceID: id, stats: s, owner: s.owner ?? owner), key)
    }

    /// Threads this run created get the service, origin, (groups) the conversation id and the group's last name.
    static func markThreads(_ db: Database, _ touched: [Int64: (group: Bool, external: String?, title: String?)], after: Int64) throws -> Int {
        let up = try db.prepare("UPDATE thread SET service = ?, origin = ?, external_id = ?, title = coalesce(?, title) WHERE id = ? AND id > ?")
        var n = 0
        for (t, v) in touched where t > after {
            up.bind(1, service).bind(2, v.group ? "group" : "dm").bind(3, v.external).bind(4, v.title).bind(5, t).bind(6, after)
            try up.run(); n += 1
        }
        return n
    }
}
