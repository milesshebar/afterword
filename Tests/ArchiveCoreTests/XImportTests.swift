import Testing
import Foundation
@testable import ArchiveCore

/// A synthetic X archive (invented ids, screen names, text and dates), shaped like the "Download an archive of your data" export.
enum XFixtures {
    static let me = "1000"

    static func ytd(_ name: String, _ json: Any) throws -> Data {
        let body = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
        return Data("window.YTD.\(name).part0 = ".utf8) + body
    }

    static func msg(_ id: String, from: String, to: String? = nil, _ text: String, at: String, reactions: [[String: Any]] = [],
                    urls: [[String: Any]] = [], media: [String] = [], edits: [Any] = []) -> [String: Any] {
        var m: [String: Any] = ["id": id, "senderId": from, "text": text, "createdAt": at, "reactions": reactions, "urls": urls,
                                "mediaUrls": media, "editHistory": edits]
        if let to { m["recipientId"] = to }
        return ["messageCreate": m]
    }

    static func conversation(_ id: String, _ events: [[String: Any]]) -> [String: Any] {
        ["dmConversation": ["conversationId": id, "messages": events]]
    }

    /// The unzipped archive: `<dir>/<name>/data/...`. Events are written newest first, as X writes them.
    @discardableResult
    static func archive(_ dir: URL, name: String = "x-archive", direct: [[String: Any]]? = nil, groups: [[String: Any]]? = nil,
                        media: [String: Data] = [:], tweets: [[String: Any]]? = nil) throws -> URL {
        let top = dir.appendingPathComponent(name)
        let data = top.appendingPathComponent("data")
        let fm = FileManager.default
        try fm.createDirectory(at: data.appendingPathComponent("direct_messages_media"), withIntermediateDirectories: true)
        try fm.createDirectory(at: data.appendingPathComponent("direct_messages_group_media"), withIntermediateDirectories: true)
        try ytd("account", [["account": ["accountId": me, "username": "owner_example", "accountDisplayName": "Owner"]]])
            .write(to: data.appendingPathComponent("account.js"))
        try ytd("direct_messages", direct ?? defaultDirect).write(to: data.appendingPathComponent("direct-messages.js"))
        try ytd("direct_messages_group", groups ?? defaultGroups).write(to: data.appendingPathComponent("direct-messages-group.js"))
        try ytd("tweets", tweets ?? defaultTweets).write(to: data.appendingPathComponent("tweets.js"))
        for (path, bytes) in (media.isEmpty ? defaultMedia : media) { try bytes.write(to: data.appendingPathComponent(path)) }
        return top
    }

    static let photo = Data("not really a jpeg, a fixture".utf8)
    static let groupPhoto = Data("another fixture image".utf8)
    static let defaultMedia: [String: Data] = [
        "direct_messages_media/5003-AbCd.jpg": photo,
        "direct_messages_group_media/6003-EfGh.jpg": groupPhoto,
    ]

    static let defaultDirect: [[String: Any]] = [
        conversation("1000-2000", [
            msg("5004", from: "2000", to: me, "", at: "2001-02-03T04:06:00.000Z"),   // nothing in it
            msg("5003", from: me, to: "2000", " https://t.co/pic1", at: "2001-02-03T04:05:30.500Z",
                urls: [["url": "https://t.co/pic1", "expanded": "https://twitter.com/messages/media/5003", "display": "pic.twitter.com/pic1"]],
                media: ["https://ton.twitter.com/dm/5003/5103/AbCd.jpg"]),
            msg("5002", from: me, to: "2000", "fish &amp; chips &lt;3 https://t.co/abc", at: "2001-02-03T04:05:10.000Z",
                reactions: [["senderId": "2000", "reactionKey": "funny", "eventId": "9", "createdAt": "2001-02-03T04:05:11.000Z"]],
                urls: [["url": "https://t.co/abc", "expanded": "https://example.org/menu", "display": "example.org/menu"]]),
            msg("5001", from: "2000", to: me, "hello there", at: "2001-02-03T04:05:06.000Z",
                reactions: [["senderId": me, "reactionKey": "like", "eventId": "8", "createdAt": "2001-02-03T04:05:07.000Z"]]),
        ]),
        conversation("3000-1000", [
            msg("5011", from: "3000", to: me, "a photo that went missing https://t.co/gone", at: "2002-01-01T00:00:00Z",
                urls: [["url": "https://t.co/gone", "expanded": "https://twitter.com/messages/media/5011", "display": "pic.twitter.com/gone"]],
                media: ["https://ton.twitter.com/dm/5011/5111/Lost.jpg"]),
        ]),
    ]

    static let defaultGroups: [[String: Any]] = [
        conversation("777", [
            msg("6003", from: "3000", " https://t.co/gp", at: "2003-05-01T10:00:03.000Z",
                urls: [["url": "https://t.co/gp", "expanded": "https://twitter.com/messages/media/6003", "display": "pic.twitter.com/gp"]],
                media: ["https://ton.twitter.com/dm/6003/6103/EfGh.jpg"]),
            msg("6002", from: me, "same words", at: "2003-05-01T10:00:02.000Z"),
            msg("6001", from: "2000", "same words", at: "2003-05-01T10:00:01.000Z"),
            ["conversationNameUpdate": ["initiatingUserId": "2000", "name": "Fixture Club", "createdAt": "2003-05-01T09:59:00.000Z"]],
            ["joinConversation": ["initiatingUserId": "2000", "participantsSnapshot": [me, "2000", "3000", "4000"], "createdAt": "2003-05-01T09:58:00.000Z"]],
        ]),
    ]

    static let defaultTweets: [[String: Any]] = [
        ["tweet": ["id_str": "1", "full_text": "@pal_one hi", "entities": ["user_mentions": [["id_str": "2000", "screen_name": "pal_one", "name": "Pal One"]]]]],
        ["tweet": ["id_str": "2", "full_text": "@pal_one again", "in_reply_to_user_id_str": "2000", "in_reply_to_screen_name": "pal_one",
                   "entities": ["user_mentions": [] as [Any]]]],
        ["tweet": ["id_str": "3", "full_text": "@PalTwo", "in_reply_to_user_id_str": "3000", "in_reply_to_screen_name": "PalTwo",
                   "entities": ["user_mentions": [] as [Any]]]],
    ]
}

struct XImportTests {
    @Test func directAndGroupMessagesMediaNamesAndReactions() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let folder = try XFixtures.archive(t.dir)

        // A dry run writes nothing, no media either.
        let dry = try XImporter.importArchive(at: folder, into: t.db, root: t.root, dryRun: true)
        #expect(dry.status == .dryRun && dry.stats.inserted == 9)
        #expect(try t.db.scalarInt("SELECT count(*) FROM message") == 0)
        #expect(try t.db.scalarInt("SELECT count(*) FROM source") == 0)
        #expect(((try? FileManager.default.subpathsOfDirectory(atPath: t.root.mediaURL.path)) ?? []).filter { $0.contains(".") }.isEmpty)

        let r = try XImporter.importArchive(at: folder.appendingPathComponent("data"), into: t.db, root: t.root, origin: "fixture.zip")
        let s = r.stats
        #expect(r.status == .imported && r.owner == "1000" && r.ownerName == "owner_example")
        #expect(s.conversations == 2 && s.groups == 1 && s.messages == 10)
        #expect(s.inserted == 9 && s.system == 2 && s.leftOutEmpty == 1 && s.heldMatches == 0)
        #expect(s.attachments == 2 && s.mediaNewFiles == 2 && s.attachmentsMissing == 1)
        #expect(s.reactions == 2 && s.people == 3 && s.named == 2 && s.threadsNew == 3)
        #expect(!s.incomplete)
        #expect(try t.db.scalarString("SELECT kind || '|' || path FROM source") == "x-archive|fixture.zip")

        // The 1:1 thread is the other account's; entities decoded, t.co expanded, the photo's own link gone.
        let pal = try t.db.scalarInt("SELECT id FROM thread WHERE key = 'x:2000'")
        #expect(try t.db.scalarString("SELECT service || '|' || origin FROM thread WHERE id = \(pal)") == "x|dm")
        #expect(try t.db.scalarString("SELECT body FROM message WHERE source_key = 'x-dm:1000-2000:5002'") == "fish & chips <3 https://example.org/menu")
        #expect(try t.db.scalarInt("SELECT is_from_me FROM message WHERE source_key = 'x-dm:1000-2000:5002'") == 1)
        #expect(try t.db.scalarInt("SELECT ts_ms FROM message WHERE source_key = 'x-dm:1000-2000:5003'") == 981_173_130_500)
        #expect(try t.db.scalarString("SELECT coalesce(body, '') FROM message WHERE source_key = 'x-dm:1000-2000:5003'") == "")
        let p = try t.db.scalarString("SELECT a.media_path FROM attachment a JOIN message m ON m.id = a.message_id WHERE m.source_key = 'x-dm:1000-2000:5003'") ?? ""
        #expect(try Data(contentsOf: t.root.resolve(relativePath: p)) == XFixtures.photo)
        #expect(try t.db.scalarString("SELECT h.normalized || '|' || h.raw || '|' || h.kind FROM message m JOIN handle h ON h.id = m.sender_handle_id WHERE m.source_key = 'x-dm:1000-2000:5001'")
                == "x:2000|@pal_one|x-user")
        #expect(try t.db.scalarString("SELECT name FROM contact_name c JOIN handle h ON h.id = c.handle_id WHERE h.normalized = 'x:2000'") == "Pal One")
        #expect(try t.db.scalarString("SELECT emoji || by_me FROM reaction r JOIN message m ON m.id = r.message_id WHERE m.source_key = 'x-dm:1000-2000:5001'") == "❤️1")
        #expect(try t.db.scalarString("SELECT emoji || by_me FROM reaction r JOIN message m ON m.id = r.message_id WHERE m.source_key = 'x-dm:1000-2000:5002'") == "😂0")
        // A media file missing from the export: its link stays, named in the body.
        #expect(try t.db.scalarString("SELECT body FROM message WHERE source_key = 'x-dm:3000-1000:5011'")
                == "a photo that went missing https://twitter.com/messages/media/5011\n[media not in the export: https://ton.twitter.com/dm/5011/5111/Lost.jpg]")
        // Someone the tweets never name keeps a readable raw spelling, not a bare number.
        #expect(try t.db.scalarInt("SELECT count(*) FROM handle WHERE raw = 'X user 4000' AND normalized = 'x:4000'") == 1)

        // The group: its own thread, every listed member, titled by its rename; events are system lines.
        let g = try t.db.scalarInt("SELECT id FROM thread WHERE key = 'x-group:777'")
        #expect(try t.db.scalarString("SELECT is_group || '|' || service || '|' || origin || '|' || external_id || '|' || title FROM thread WHERE id = \(g)")
                == "1|x|group|777|Fixture Club")
        #expect(try t.db.scalarInt("SELECT count(*) FROM thread_member WHERE thread_id = \(g)") == 3)
        #expect(try t.db.scalarString("SELECT group_concat(kind || ':' || note, ' / ') FROM (SELECT kind, note FROM message WHERE thread_id = \(g) AND kind IS NOT NULL ORDER BY ts_ms)")
                == "system:Added you to the group (4 members) / system:Named the group \u{201C}Fixture Club\u{201D}")
        // Two people sending the same words a second apart are two messages.
        #expect(try t.db.scalarInt("SELECT count(*) FROM message WHERE thread_id = \(g) AND body = 'same words'") == 2)
        #expect(try t.db.scalarInt("SELECT count(*) FROM attachment a JOIN message m ON m.id = a.message_id WHERE m.thread_id = \(g)") == 1)

        #expect(try XImporter.importArchive(at: folder, into: t.db, root: t.root).status == .alreadyImported)
    }

    @Test func aConversationThatIsNotTheOwnersOrAnUnknownEventWritesNothing() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let notMine = try XFixtures.archive(t.dir, name: "a", direct: XFixtures.defaultDirect + [
            XFixtures.conversation("2000-3000", [XFixtures.msg("7001", from: "2000", to: "3000", "between two others", at: "2004-01-01T00:00:00.000Z")]),
        ])
        #expect(throws: ArchiveError.self) { try XImporter.importArchive(at: notMine, into: t.db, root: t.root) }
        #expect(try t.db.scalarInt("SELECT count(*) FROM message") == 0)
        #expect(try t.db.scalarInt("SELECT count(*) FROM source") == 0)

        let unknown = try XFixtures.archive(t.dir, name: "b", groups: [
            XFixtures.conversation("888", [["somethingNew": ["createdAt": "2004-01-01T00:00:00.000Z"]],
                                           XFixtures.msg("7101", from: XFixtures.me, "hi", at: "2004-01-01T00:00:01.000Z")]),
        ])
        let dry = try XImporter.importArchive(at: unknown, into: t.db, root: t.root, dryRun: true)
        #expect(dry.stats.leftOutUnknown == 1 && dry.stats.incomplete)
        #expect(throws: ArchiveError.self) { try XImporter.importArchive(at: unknown, into: t.db, root: t.root) }
        #expect(try t.db.scalarInt("SELECT count(*) FROM message") == 0)
        #expect(((try? FileManager.default.subpathsOfDirectory(atPath: t.root.mediaURL.path)) ?? []).filter { $0.contains(".") }.isEmpty)

        // Allowed: the rest is written, and a later run reads the archive again (the written rows are held).
        let first = try XImporter.importArchive(at: unknown, into: t.db, root: t.root, allowIncomplete: true)
        #expect(first.status == .imported && first.stats.inserted == 5)
        let again = try XImporter.importArchive(at: unknown, into: t.db, root: t.root, allowIncomplete: true)
        #expect(again.status == .imported && again.stats.inserted == 0 && again.stats.heldMatches == 5)
    }

    @Test func aLaterArchiveAddsOnlyWhatIsNew() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let older = try XFixtures.archive(t.dir, name: "old")
        _ = try XImporter.importArchive(at: older, into: t.db, root: t.root)
        let newer = try XFixtures.archive(t.dir, name: "new", direct: [
            XFixtures.conversation("1000-2000", [
                XFixtures.msg("5005", from: "2000", to: XFixtures.me, "a newer one", at: "2005-01-01T00:00:00.000Z"),
                XFixtures.msg("5001", from: "2000", to: XFixtures.me, "hello there", at: "2001-02-03T04:05:06.000Z"),
            ]),
        ])
        let r = try XImporter.importArchive(at: newer, into: t.db, root: t.root)
        // The new message only; the one both archives carry and the whole group (events included) are held.
        #expect(r.stats.inserted == 1 && r.stats.heldMatches == 6)
        #expect(try t.db.scalarInt("SELECT count(*) FROM message WHERE body = 'hello there'") == 1)
        #expect(try t.db.scalarInt("SELECT count(*) FROM thread WHERE key = 'x:2000'") == 1)
    }

    @Test func helpers() {
        #expect(XImporter.decodeEntities("a &amp;lt; b &gt; c") == "a &lt; b > c")
        #expect(XImporter.date("2011-05-26T22:44:37.000Z") == 1_306_449_877_000)
        #expect(XImporter.date("2011-05-26T22:44:37Z") == 1_306_449_877_000)
        #expect(XImporter.date("yesterday") == nil)
        #expect(XImporter.mediaFileName("https://video.twimg.com/dm_video/1/vid/2/AbCd.mp4?tag=1") == "AbCd.mp4")
        #expect(XImporter.mediaFileName("https://ton.twitter.com/dm/5003/5103/AbCd.jpg") == "AbCd.jpg")
        #expect(ServiceKey.of(messageService: "x") == .x && ServiceKey.x.label == "X")
    }
}
