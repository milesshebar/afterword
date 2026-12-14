import Testing
import Foundation
@testable import ArchiveCore

/// Synthetic Slack workspace exports in the real layout (invented people, ids and text), with the ids of `SlackFixtures` so an
/// export can overlap a cache import of the same workspace.
enum SlackExportFixtures {
    typealias F = SlackFixtures
    static let app = "UAPP00001"

    static func user(_ id: String, _ name: String, bot: Bool = false, deleted: Bool = false, team: String = F.team) -> [String: Any] {
        // A deleted account keeps its name only in the profile, as real exports do.
        var u: [String: Any] = ["id": id, "team_id": team, "name": name.lowercased(), "deleted": deleted, "is_bot": bot,
                                "profile": ["real_name": name, "display_name": ""]]
        if !deleted { u["real_name"] = name }
        return u
    }
    static let users: [[String: Any]] = [user(F.me, "Owner Test"), user(F.ann, "Ann Example"), user(F.bo, "Bo Sample", deleted: true),
                                         user(F.cy, "Cy Person"), user(app, "Drive App", bot: true)]

    static func msg(_ dt: Int, user: String?, text: String, _ extra: [String: Any] = [:]) -> [String: Any] {
        var m: [String: Any] = ["type": "message", "ts": F.ts(dt), "text": text]
        if let user { m["user"] = user }
        for (k, v) in extra { m[k] = v }
        return m
    }

    static func put(_ v: Any, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: v, options: [.sortedKeys]).write(to: url)
    }

    /// Writes an export: `days` maps a conversation folder to its day files (`[day: [message]]`).
    static func write(to dir: URL, users: [[String: Any]] = users, channels: [[String: Any]]? = nil, mpims: [[String: Any]]? = nil,
                      dms: [[String: Any]]? = nil, days: [String: [String: [[String: Any]]]]) throws -> URL {
        try put(users, dir.appendingPathComponent("users.json"))
        try put(channels ?? [["id": F.general, "name": "general", "created": F.t0, "members": [F.me, F.ann, F.bo]]], dir.appendingPathComponent("channels.json"))
        if let mpims { try put(mpims, dir.appendingPathComponent("mpims.json")) }
        if let dms { try put(dms, dir.appendingPathComponent("dms.json")) }
        try put([[String: Any]](), dir.appendingPathComponent("integration_logs.json"))
        for (folder, files) in days { for (day, ms) in files { try put(ms, dir.appendingPathComponent(folder).appendingPathComponent(day + ".json")) } }
        return dir
    }

    static let mpim: [String: Any] = ["id": F.group, "name": "mpdm-owner--bo--cy-1", "members": [F.me, F.bo, F.cy]]
    static let dm: [String: Any] = ["id": F.dmAnn, "members": [F.me, F.ann]]
}

@Suite struct SlackExportTests {
    typealias F = SlackFixtures
    typealias X = SlackExportFixtures
    static func sk(_ cid: String, _ dt: Int) -> String { "slack:\(F.team):\(cid):\(F.ts(dt))" }

    /// On an empty archive an export makes what the cache would: the same keys, threads, titles, people, lines and reactions.
    @Test func anExportIsWrittenLikeTheCache() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let token = "?t=xoxe-1111-2222-3333-abcdef"
        let dir = try X.write(to: t.dir.appendingPathComponent("export"), mpims: [X.mpim], dms: [X.dm], days: [
            "general": [
                "2020-09-13": [
                    X.msg(0, user: F.ann, text: "<@\(F.ann)> has joined the channel", ["subtype": "channel_join", "inviter": F.me]),
                    X.msg(10, user: F.ann, text: "hello <@\(F.me)> &amp; <#\(F.general)|general>",
                          ["reactions": [["name": "+1", "users": [F.bo, F.me], "count": 2]], "edited": ["user": F.ann, "ts": F.ts(12)]]),
                    X.msg(20, user: F.me, text: "", ["files": [["id": "FIMG00001", "name": "frame.png", "title": "frame.png", "pretty_type": "PNG", "mode": "hosted",
                                                                "url_private": "https://files.slack.com/files-pri/\(F.team)-FIMG00001/frame.png\(token)"]], "upload": true]),
                ],
                "2020-09-14": [
                    X.msg(90_000, user: F.bo, text: "a reply", ["thread_ts": F.ts(10), "parent_user_id": F.ann]),
                    X.msg(90_010, user: F.ann, text: "set the channel description: cuts", ["subtype": "channel_purpose", "purpose": "cuts"]),
                ],
            ],
            F.dmAnn: ["2020-09-13": [
                X.msg(100, user: F.ann, text: "hi Owner"),
                X.msg(110, user: F.me, text: "the doc", ["files": [["id": "FEXT00001", "title": "Cut notes", "pretty_type": "Google Docs", "mode": "external", "is_external": true,
                                                                      "external_type": "gdrive", "external_url": "https://docs.google.com/document/d/x/edit",
                                                                      "url_private": "https://docs.google.com/document/d/x/edit"]]]),
            ]],
            "mpdm-owner--bo--cy-1": ["2020-09-13": [X.msg(200, user: F.cy, text: "group hello 😀")]],
        ])
        let ledger = t.dir.appendingPathComponent("export.tsv")
        let r = try SlackExportImporter.importExport(at: dir, me: F.me, workspaceName: "Test Works", into: t.db, origin: "host:/x/export.zip", ledger: ledger)
        let s = r.stats
        #expect(r.status == .imported && s.saves == 4 && s.unreadableSaves == 0 && s.distinct == 8 && s.inserted == 8 && s.heldKnown == 0)
        #expect(s.system == 2 && s.threadReplies == 1 && s.edited == 1 && s.filesNoted == 2 && s.reactions == 2 && s.heldTextDiffers == 0)
        func one(_ sql: String) throws -> String? { try t.db.scalarString(sql) }
        #expect(try one("SELECT body FROM message WHERE source_key = '\(Self.sk(F.general, 10))'") == "hello @Owner Test & #general")
        #expect(try t.db.scalarInt("SELECT ts_ms FROM message WHERE source_key = '\(Self.sk(F.general, 10))'") == Int64(F.t0 + 10) * 1000)
        #expect(try one("SELECT kind || '|' || note FROM message WHERE source_key = '\(Self.sk(F.general, 0))'") == "system|Slack: Ann Example joined #general (added by you)")
        #expect(try one("SELECT kind || '|' || note FROM message WHERE source_key = '\(Self.sk(F.general, 20))'") == "system|(PNG “frame.png” not attached (the Slack export keeps no copy))")
        #expect(try one("SELECT kind || '|' || note FROM message WHERE source_key = '\(Self.sk(F.general, 90_010))'") == "system|Slack (channel purpose): set the channel description: cuts")
        #expect(try one("SELECT note FROM message WHERE source_key = '\(Self.sk(F.general, 90_000))'")?.hasPrefix("a reply in the thread of the message of ") == true)
        #expect(try one("SELECT body || '|' || note FROM message WHERE source_key = '\(Self.sk(F.dmAnn, 110))'")
                == "the doc|a link to Google Docs “Cut notes” on gdrive: https://docs.google.com/document/d/x/edit")
        // The access token in a file's address is never kept.
        #expect(try t.db.scalarInt("SELECT count(*) FROM message WHERE note LIKE '%xox%' OR body LIKE '%xox%'") == 0)
        #expect(!(try String(contentsOf: ledger, encoding: .utf8)).contains("xox"))
        // From me = the named owner; a deleted person keeps the profile's name.
        #expect(try t.db.scalarInt("SELECT is_from_me FROM message WHERE source_key = '\(Self.sk(F.dmAnn, 110))' AND sender_handle_id IS NULL") == 1)
        #expect(try one("SELECT raw FROM handle WHERE normalized = 'slack:\(F.team):\(F.bo)'") == "Bo Sample")
        let rx = try one("""
            SELECT group_concat(x, ',') FROM (SELECT r.emoji || '/' || r.by_me || '/' || coalesce(h.normalized, '-') AS x FROM reaction r JOIN message m ON m.id = r.message_id
            LEFT JOIN handle h ON h.id = r.actor_handle_id WHERE m.source_key = '\(Self.sk(F.general, 10))' ORDER BY 1)
            """)
        #expect(rx == "👍/0/slack:\(F.team):\(F.bo),👍/1/-")
        let titles = try one("SELECT group_concat(x, ' | ') FROM (SELECT key || '=' || service || '/' || origin || '/' || is_group || '/' || title AS x FROM thread WHERE service = 'slack' ORDER BY key)")
        #expect(titles == "slack:\(F.team):\(F.general)=slack/channel/1/#general · Test Works Slack | slack:\(F.team):\(F.dmAnn)=slack/dm/0/Ann Example · Test Works Slack | slack:\(F.team):\(F.group)=slack/group/1/Bo Sample, Cy Person · Test Works Slack")
        #expect(try t.db.scalarInt("SELECT count(*) FROM source WHERE kind = 'slack-export' AND path = 'host:/x/export.zip'") == 1)
        let lines = try String(contentsOf: ledger, encoding: .utf8).split(separator: "\n").dropFirst().map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
        #expect(lines.count == 8 && lines.allSatisfy { $0[9] == "new" })
        #expect(lines.first { $0[4] == F.ts(10) }?[0] == "host:/x/export.zip/general/2020-09-13.json")
        // A second run adds nothing.
        let before = try t.db.scalarInt("SELECT count(*) FROM message")
        #expect(try SlackExportImporter.importExport(at: dir, me: F.me, workspaceName: "Test Works", into: t.db).status == .alreadyImported)
        #expect(try t.db.scalarInt("SELECT count(*) FROM message") == before)
    }

    /// Over a cache import of the same workspace the export adds only messages the archive lacks, into the threads it holds,
    /// changes no row it holds, and says of each held message whether its text (whitespace collapsed) is the archive's.
    @Test func anExportOverTheCacheAddsOnlyWhatIsMissing() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        _ = try SlackCacheImporter.importCache(at: try F.cache(dir: t.dir.appendingPathComponent("cache")), into: t.db)
        func dump(_ sql: String) throws -> [String] {
            let st = try t.db.prepare(sql); var out: [String] = []
            while try st.step() { out.append(st.string(0) ?? "") }
            return out
        }
        let rowsSQL = "SELECT id || '|' || thread_id || '|' || quote(sender_handle_id) || '|' || ts_ms || '|' || quote(body) || '|' || quote(note) || '|' || quote(kind) || '|' || quote(canonical_id) FROM message ORDER BY id"
        let before = try dump(rowsSQL)
        let reactionsBefore = try dump("SELECT message_id || '|' || emoji || '|' || quote(actor_handle_id) FROM reaction ORDER BY rowid")
        let threads = try t.db.scalarInt("SELECT count(*) FROM thread")
        let dir = try X.write(to: t.dir.appendingPathComponent("export"), dms: [X.dm], days: [
            "general": ["2020-09-13": [
                X.msg(0, user: F.ann, text: "<@\(F.ann)> has joined the channel", ["subtype": "channel_join"]),
                X.msg(10, user: F.ann, text: "final \n  words ", ["reactions": [["name": "heart", "users": [F.cy], "count": 1]]]),
                X.msg(20, user: F.me, text: "see <https://example.com/a|the cut> &amp; <#\(F.general)|general>, <@\(F.ann)>"),
                X.msg(300, user: F.ann, text: "only the export has this"),
            ]],
            F.dmAnn: ["2020-09-13": [X.msg(100, user: F.ann, text: "hi Owner, as the export has it")]],
        ])
        let ledger = t.dir.appendingPathComponent("export.tsv")
        let r = try SlackExportImporter.importExport(at: dir, me: F.me, workspaceName: "Test Works", into: t.db, ledger: ledger)
        #expect(r.status == .imported && r.stats.inserted == 1 && r.stats.heldKnown == 4 && r.stats.heldTextDiffers == 1)
        // Every old row as it was; the new one in the thread the cache made; no reaction added to a held message.
        let after = try dump(rowsSQL)
        #expect(Array(after.prefix(before.count)) == before && after.count == before.count + 1)
        #expect(try dump("SELECT message_id || '|' || emoji || '|' || quote(actor_handle_id) FROM reaction ORDER BY rowid") == reactionsBefore)
        #expect(try t.db.scalarInt("SELECT count(*) FROM thread") == threads)
        #expect(try t.db.scalarString("SELECT t.key FROM message m JOIN thread t ON t.id = m.thread_id WHERE m.source_key = '\(Self.sk(F.general, 300))'") == "slack:\(F.team):\(F.general)")
        let notes = Dictionary(uniqueKeysWithValues: try String(contentsOf: ledger, encoding: .utf8).split(separator: "\n").dropFirst()
            .map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }.map { ($0[2] + "@" + $0[4], $0[9] + " " + $0[17]) })
        let id = { (cid: String, dt: Int) in try t.db.scalarInt("SELECT id FROM message WHERE source_key = '\(Self.sk(cid, dt))'") }
        #expect(notes["\(F.general)@\(F.ts(10))"] == "held-source-key archive row \(try id(F.general, 10)), same text")
        #expect(notes["\(F.general)@\(F.ts(20))"] == "held-source-key archive row \(try id(F.general, 20)), same text")
        #expect(notes["\(F.general)@\(F.ts(0))"] == "held-source-key archive row \(try id(F.general, 0))")
        #expect(notes["\(F.dmAnn)@\(F.ts(100))"] == "held-source-key archive row \(try id(F.dmAnn, 100)), text differs")
        #expect(notes["\(F.general)@\(F.ts(300))"]?.hasPrefix("new ") == true)
    }

    /// The owner is named, and must be a person of the export; nothing is written otherwise.
    @Test func theOwnerMustBeAPersonOfTheExport() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let dir = try X.write(to: t.dir.appendingPathComponent("export"), days: ["general": ["2020-09-13": [X.msg(1, user: F.ann, text: "hi")]]])
        #expect(throws: (any Error).self) { try SlackExportImporter.importExport(at: dir, me: "UNOBODY01", into: t.db) }
        #expect(throws: (any Error).self) { try SlackExportImporter.importExport(at: dir, me: X.app, into: t.db) }
        let noTeam = try X.write(to: t.dir.appendingPathComponent("export2"), users: [X.user(F.me, "Owner Test", team: "not a team")], days: [:])
        #expect(throws: (any Error).self) { try SlackExportImporter.importExport(at: noTeam, me: F.me, into: t.db) }
        #expect(throws: (any Error).self) { try SlackExportImporter.importExport(at: t.dir.appendingPathComponent("cache-not-export"), me: F.me, into: t.db) }
        #expect(try t.db.scalarInt("SELECT count(*) FROM source WHERE kind = 'slack-export'") == 0)
        #expect(try t.db.scalarInt("SELECT count(*) FROM message") == 0)
    }

    /// A day file that is not a list of messages, and JSON outside any listed conversation's folder, are in the ledger, not read.
    @Test func unreadableAndUnlistedFilesAreLedgered() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let dir = try X.write(to: t.dir.appendingPathComponent("export"), days: [
            "general": ["2020-09-13": [X.msg(1, user: F.ann, text: "hi")]],
            "not-listed": ["2020-09-13": [X.msg(2, user: F.ann, text: "from a folder no list names")]],
        ])
        try Data("{\"truncated\": ".utf8).write(to: dir.appendingPathComponent("general/2020-09-14.json"))
        let ledger = t.dir.appendingPathComponent("export.tsv")
        let r = try SlackExportImporter.importExport(at: dir, me: F.me, into: t.db, ledger: ledger)
        #expect(r.stats.inserted == 1 && r.stats.saves == 1 && r.stats.unreadableSaves == 1)
        let decisions = try String(contentsOf: ledger, encoding: .utf8).split(separator: "\n").dropFirst().map { $0.split(separator: "\t", omittingEmptySubsequences: false)[9] }
        #expect(decisions.sorted() == ["left-out-not-a-listed-conversation", "left-out-unreadable-save", "new"])
        // With no workspace name the title says the team id.
        #expect(try t.db.scalarString("SELECT title FROM thread WHERE key = 'slack:\(F.team):\(F.general)'") == "#general · \(F.team) Slack")
    }

    @Test func aFilesAddressLosesOnlyItsToken() {
        #expect(SlackCacheImporter.withoutToken("https://files.slack.com/files-pri/T1-F1/a.png?t=xoxe-1-2-3") == "https://files.slack.com/files-pri/T1-F1/a.png")
        #expect(SlackCacheImporter.withoutToken("https://x.y/a?id=4&t=xoxb-9") == "https://x.y/a?id=4")
        #expect(SlackCacheImporter.withoutToken("https://docs.google.com/document/d/x/edit?usp=sharing") == "https://docs.google.com/document/d/x/edit?usp=sharing")
        #expect(SlackCacheImporter.collapsed(" a \n\t b  ") == "a b")
    }
}
