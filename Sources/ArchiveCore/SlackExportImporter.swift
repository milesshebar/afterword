import Foundation

/// A Slack workspace export (a workspace admin's "Export data": a zip, unzipped first and read as a folder). At the top `users.json`
/// and `channels.json` (public channels), and in an export that has them `groups.json` (private channels), `mpims.json` (group DMs)
/// and `dms.json` (DMs); one folder per conversation (a channel's or group DM's `name`, a DM's `id`) of `<YYYY-MM-DD>.json` day files,
/// each a JSON array of messages in the Web API's form (`ts`, `user`, `text`, `subtype`, `files`, `reactions`, `thread_ts`, `edited`).
///
/// Its messages are written exactly as the desktop cache's are (`SlackCacheImporter.write`): the same thread per conversation
/// (`slack:<team>:<conversation>`), the same key per message (`slack:<team>:<conversation>:<ts>`), the same people (`slack-user`
/// handles `slack:<team>:<user>`), system lines, notes and reactions. So a message the cache (or an earlier export) brought in is
/// held by its key and never written twice: the export adds only what the archive lacks, and changes no row it holds. A held
/// message's text is compared with the archive row's (whitespace collapsed) and the ledger says "same text" or "text differs".
///
/// An export does not say whose it is: the caller names the owner (`me`, a person in `users.json`, not an app), and the export's
/// workspace is that person's `team_id`. Nor does it name the workspace: `workspaceName` titles new threads ("#general · <name>
/// Slack"), as the cache's team name does. Files are a note; the export lists them, but their addresses carry an access token
/// (never kept) and no file itself.
public enum SlackExportImporter {
    public static let kind = "slack-export"
    public static let keeper = "the Slack export"

    /// A JSON value as a `V8Value`, so the cache importer's reading of a message applies unchanged.
    struct Value: Decodable {
        let v: V8Value
        struct Key: CodingKey {
            var stringValue: String; var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { nil }
        }
        init(from d: Decoder) throws {
            if let o = try? d.container(keyedBy: Key.self) {
                var out: [String: V8Value] = [:]
                for k in o.allKeys { out[k.stringValue] = try o.decode(Value.self, forKey: k).v }
                v = .object(out); return
            }
            if var a = try? d.unkeyedContainer() {
                var out: [V8Value] = []
                while !a.isAtEnd { out.append(try a.decode(Value.self).v) }
                v = .array(out); return
            }
            let s = try d.singleValueContainer()
            if s.decodeNil() { v = .null }
            else if let b = try? s.decode(Bool.self) { v = .bool(b) }
            else if let n = try? s.decode(Double.self) { v = .number(n) }
            else { v = .string(try s.decode(String.self)) }
        }
    }

    static func readJSON(_ url: URL) throws -> V8Value { try JSONDecoder().decode(Value.self, from: Data(contentsOf: url)).v }

    /// The conversation lists of an export, with what the cache's channel records say of each kind.
    static let lists: [(file: String, flags: [String: V8Value])] = [
        ("channels.json", [:]),
        ("groups.json", ["is_private": .bool(true)]),
        ("mpims.json", ["is_mpim": .bool(true)]),
        ("dms.json", ["is_im": .bool(true)]),
    ]

    static func isDayFile(_ name: String) -> Bool {
        name.range(of: #"^\d{4}-\d{2}-\d{2}\.json$"#, options: .regularExpression) != nil
    }

    public static func importExport(at dir: URL, me: String, workspaceName: String? = nil, into db: Database, origin: String? = nil,
                                    holdKeys: Set<String> = [], ledger: URL? = nil) throws -> SlackImportReport {
        let fm = FileManager.default
        let usersURL = dir.appendingPathComponent("users.json"), channelsURL = dir.appendingPathComponent("channels.json")
        guard fm.fileExists(atPath: usersURL.path), fm.fileExists(atPath: channelsURL.path) else {
            throw ArchiveError("\(dir.path) is not an unzipped Slack export (no users.json and channels.json at its top)")
        }
        // The owner and the workspace: a person of users.json (an app cannot be the owner), whose team_id is a Slack team id.
        var members: [String: [String: V8Value]] = [:]
        for u in try readJSON(usersURL).array ?? [] { if let o = u.object, let id = o["id"]?.text { members[id] = o } }
        guard let mine = members[me] else { throw ArchiveError("\(me) is not a person in users.json: name the export's owner by user id") }
        if mine["is_bot"]?.bool == true || me == "USLACKBOT" { throw ArchiveError("\(me) is an app in users.json, not a person") }
        guard let team = mine["team_id"]?.text, SlackCacheImporter.isTeamID(team) else { throw ArchiveError("\(me) has no Slack team id (team_id) in users.json") }

        // Conversations, each with the folder its day files are in.
        var channels: [String: [String: V8Value]] = [:]
        var folders: [(folder: String, cid: String)] = []
        for (file, flags) in lists {
            let u = dir.appendingPathComponent(file)
            guard fm.fileExists(atPath: u.path) else { continue }
            for c in try readJSON(u).array ?? [] {
                guard var o = c.object, let id = o["id"]?.text else { continue }
                for (k, v) in flags { o[k] = v }
                if o["is_im"]?.bool == true {
                    // A DM's other person is the member who is not the owner (a DM with oneself has only the owner).
                    let ms = (o["members"]?.array ?? []).compactMap(\.text)
                    if let other = ms.first(where: { $0 != me }) ?? ms.first { o["user"] = .string(other) }
                }
                guard channels[id] == nil else { throw ArchiveError("conversation \(id) is listed twice in the export") }
                channels[id] = o
                let folder = o["is_im"]?.bool == true ? id : (o["name"]?.text ?? id)
                guard !folder.contains("/"), folder != "..", folder != "." else { throw ArchiveError("conversation \(id) names an unsafe folder “\(folder)”") }
                folders.append((folder, id))
            }
        }

        // Every JSON file of the export is the source's identity (path and sha256), so the same export imports once.
        guard let e = fm.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey]) else { throw ArchiveError("cannot list \(dir.path)") }
        let basePath = dir.standardizedFileURL.path
        var all: [(rel: String, url: URL)] = []
        for case let u as URL in e where u.pathExtension == "json" {
            guard (try? u.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            var rel = u.standardizedFileURL.path
            if rel.hasPrefix(basePath + "/") { rel.removeFirst(basePath.count + 1) }
            all.append((rel, u))
        }
        all.sort { $0.rel < $1.rel }
        var listing = "", bytes: Int64 = 0
        for f in all { let (sha, n) = try Hashing.sha256Hex(ofFile: f.url); listing += "\(f.rel)\t\(sha)\n"; bytes += n }
        let key = "slack-export:" + Data(listing.utf8).withUnsafeBytes { Hashing.sha256Hex($0) } + ":me=\(me)"
            + (holdKeys.isEmpty ? "" : ":hold=\(holdKeys.count)/\(String(UInt64(bitPattern: Hashing.fnv1a(holdKeys.sorted().joined(separator: "\n"))), radix: 16))")
        if let done = try SlackCacheImporter.alreadyImported(key: key, db: db, ledger: ledger) { return done }

        // The merged view the cache importer writes from: one "save" per day file, in date order within each conversation.
        var merged = SlackCacheImporter.Merged()
        var w = SlackCacheImporter.Workspace(id: team, name: workspaceName, me: me)
        w.members = members
        w.channels = channels
        let listed = Set(folders.map(\.folder))
        var unlisted: [String] = []
        for (folder, cid) in folders.sorted(by: { $0.folder < $1.folder }) {
            let fdir = dir.appendingPathComponent(folder)
            let days = ((try? fm.contentsOfDirectory(atPath: fdir.path)) ?? []).sorted()
            for day in days {
                let rel = folder + "/" + day
                guard isDayFile(day) else { if day.hasSuffix(".json") { unlisted.append(rel) }; continue }
                var save = SlackCacheImporter.Save(file: rel, number: (0, merged.saves.count), state: nil, error: nil)
                save.team = team
                do {
                    let v = try readJSON(fdir.appendingPathComponent(day))
                    guard v.array != nil else { throw ArchiveError("not a list of messages") }
                    save.state = v
                } catch { save.error = "\(error)" }
                merged.saves.append(save)
                let idx = merged.saves.count - 1
                for mv in save.state?.array ?? [] {
                    guard let msg = mv.object, let ts = msg["ts"]?.text else { continue }
                    merged.copies["\(team)|\(cid)|\(ts)", default: []].append(.init(message: msg, save: idx, reactions: msg["reactions"]?.array ?? []))
                }
            }
        }
        // JSON files in no listed conversation's folder (and not the lists themselves) are named in the ledger, not read.
        let tops = Set(["users.json", "integration_logs.json", "canvases.json", "huddle_transcripts.json"] + lists.map(\.file))
        for f in all where !tops.contains(f.rel) {
            let parts = f.rel.split(separator: "/")
            if parts.count != 2 || !listed.contains(String(parts[0])) { unlisted.append(f.rel) }
        }
        merged.workspaces[team] = w

        var stats = SlackImportStats()
        stats.saves = merged.saves.filter { $0.state != nil && $0.error == nil }.count
        stats.unreadableSaves = merged.saves.count - stats.saves
        stats.versions = merged.copies.values.reduce(0) { $0 + $1.count }
        stats.distinct = merged.copies.count
        var out = [SlackCacheImporter.ledgerHeader]
        let base = origin ?? dir.path
        // A ledger line for a file, not a message (built in parts: long literals are slow for the Linux type checker).
        func fileLine(_ rel: String, _ decision: String, _ note: String) -> String {
            let blank: [String] = Array(repeating: "", count: 7)
            var fields: [String] = [base + "/" + rel, team]
            fields += blank
            fields.append(decision)
            fields += blank
            fields.append(note.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " "))
            return fields.joined(separator: "\t")
        }
        for s in merged.saves where s.state == nil || s.error != nil { out.append(fileLine(s.file, "left-out-unreadable-save", s.error ?? "")) }
        for rel in Set(unlisted).sorted() {
            out.append(fileLine(rel, "left-out-not-a-listed-conversation", "a file in no folder of channels, groups, mpims or dms.json"))
        }
        return try SlackCacheImporter.write(merged, into: db, kind: kind, base: base, key: key, bytes: bytes, holdKeys: holdKeys, stats: stats,
                                            ledgerLines: out, keeper: keeper, compareHeldText: true, ledger: ledger)
    }
}
