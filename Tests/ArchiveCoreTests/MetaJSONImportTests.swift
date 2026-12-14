import Testing
import Foundation
@testable import ArchiveCore

// Meta exports made in JSON (message_N.json), and a second account's export imported as that account's. Synthetic only: invented
// names, text and ids; the page shape (keys, UTF-8 strings spelled as Latin-1 code points, newest first) is the real exports'.

enum MetaJSONFixtures {
    /// Meta's spelling of a string: each UTF-8 byte written as one code point.
    static func mangle(_ s: String) -> String { String(String.UnicodeScalarView(s.utf8.map { Unicode.Scalar($0) })) }

    static func mangled(_ v: Any) -> Any {
        if let s = v as? String { return mangle(s) }
        if let a = v as? [Any] { return a.map(mangled) }
        if let d = v as? [String: Any] { return d.mapValues(mangled) }
        return v
    }

    /// One page: participants (names), title, messages newest first.
    static func page(participants: [String], title: String, _ messages: [[String: Any]]) -> Data {
        let obj: [String: Any] = ["participants": participants.map { ["name": $0] }, "title": title, "messages": messages,
                                  "is_still_participant": true, "thread_path": "inbox/x", "magic_words": [Any]()]
        return try! JSONSerialization.data(withJSONObject: mangled(obj))
    }

    static func msg(_ sender: String, _ ms: Int64, _ text: String? = nil, share: String? = nil, videos: [String] = [], photos: [String] = [],
                    reactions: [(String, String)] = []) -> [String: Any] {
        var m: [String: Any] = ["sender_name": sender, "timestamp_ms": ms, "is_geoblocked_for_viewer": false]
        if let text { m["content"] = text }
        if let share { m["share"] = ["link": share, "share_text": "a caption of the shared post", "original_content_owner": "someone.else"] }
        if !videos.isEmpty { m["videos"] = videos.map { ["uri": $0, "creation_timestamp": 1] } }
        if !photos.isEmpty { m["photos"] = photos.map { ["uri": $0, "creation_timestamp": 1] } }
        if !reactions.isEmpty { m["reactions"] = reactions.map { ["reaction": $0.0, "actor": $0.1, "timestamp": 1] } }
        return m
    }

    @discardableResult
    static func writeThread(root: URL, category: String = "inbox", folder: String, pages: [Data], media: [String: [UInt8]] = [:]) -> URL {
        let dir = root.appendingPathComponent("your_instagram_activity/messages/\(category)/\(folder)")
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (i, p) in pages.enumerated() { try! p.write(to: dir.appendingPathComponent("message_\(i + 1).json")) }
        for (rel, bytes) in media {
            let u = root.appendingPathComponent(rel)
            try! FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try! Data(bytes).write(to: u)
        }
        return dir
    }
}

private func q(_ db: Database, _ sql: String) throws -> Int64 { try db.scalarInt(sql) }
private func qs(_ db: Database, _ sql: String) throws -> String? { try db.scalarString(sql) }

@Suite struct MetaJSONParserTests {
    @Test func repairsMetasLatin1SpelledUTF8AndLeavesRealTextAlone() {
        #expect(MetaJSONParser.repair(MetaJSONFixtures.mangle("it\u{2019}s caf\u{E9} \u{1F37A}")) == "it\u{2019}s caf\u{E9} \u{1F37A}")
        #expect(MetaJSONParser.repair("plain") == "plain")
        #expect(MetaJSONParser.repair("caf\u{E9}") == "caf\u{E9}")              // one Latin-1 letter is not valid UTF-8: kept
        #expect(MetaJSONParser.repair("\u{2764}") == "\u{2764}")                // already real text
    }

    @Test func readsSendersExactTimesSharesMediaReactionsAndParticipants() throws {
        let data = MetaJSONFixtures.page(participants: ["Alice Ex", "acct"], title: "Alice Ex", [
            MetaJSONFixtures.msg("acct", 1_605_000_002_500, share: "https://ig.example.invalid/p/abc/"),
            MetaJSONFixtures.msg("Alice Ex", 1_605_000_001_000, "caf\u{E9} \u{1F37A}", videos: ["your_instagram_activity/messages/inbox/a_1/videos/1.mp4"],
                                 reactions: [("\u{2764}\u{FE0F}", "acct")]),
            MetaJSONFixtures.msg("Alice Ex", 1_605_000_000_000),
        ])
        let page = try MetaJSONParser.parse(data: data)
        #expect(page.isJSON && page.title == "Alice Ex" && page.participants == ["Alice Ex", "acct"])
        #expect(page.blocks.count == 3 && page.blocks.allSatisfy(\.hasTime))
        let s = page.blocks[0], v = page.blocks[1]
        #expect(s.sender == "acct" && s.tsMs == 1_605_000_002_500 && s.text.isEmpty && s.shareLinks == ["https://ig.example.invalid/p/abc/"])
        #expect(v.text == "caf\u{E9} \u{1F37A}" && v.media == [MetaMediaRef(path: "your_instagram_activity/messages/inbox/a_1/videos/1.mp4", kind: .video)])
        #expect(v.reactions.count == 1 && v.reactions[0].emoji == "\u{2764}\u{FE0F}" && v.reactions[0].name == "acct")
        #expect(page.blocks[2].text.isEmpty && page.blocks[2].media.isEmpty)
    }

    @Test func englishInstagramLinesMapToTheNotesTheBurmeseOnesGet() {
        #expect(InstagramSystemLines.translateEnglish("Liked a message", actor: "Alice Ex") == .init(kind: "system", note: "Alice Ex liked a message", fallback: false))
        #expect(InstagramSystemLines.translateEnglish("Reacted \u{2764}\u{FE0F} to your message ", actor: "Alice Ex", isMe: true)
                == .init(kind: "system", note: "You reacted \u{2764}\u{FE0F} to your message", fallback: false))
        #expect(InstagramSystemLines.translateEnglish("Liked a message from you", actor: "Alice Ex") == nil)
    }
}

@Suite struct MetaJSONImportTests {
    @Test func aJSONExportImportsWithExactTimesTheOwnerFromTheParticipantsAndEnglishLikeLines() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let ex = Fixtures.tempDir("igjson"); defer { try? FileManager.default.removeItem(at: ex) }
        let rel = "your_instagram_activity/messages/inbox/alice_1/videos/9.mp4"
        MetaJSONFixtures.writeThread(root: ex, folder: "alice_1", pages: [MetaJSONFixtures.page(participants: ["Alice Ex", "Test Me"], title: "Alice Ex", [
            MetaJSONFixtures.msg("Alice Ex", 1_605_000_005_000, "Liked a message"),
            MetaJSONFixtures.msg("Test Me", 1_605_000_004_000, videos: [rel]),
            MetaJSONFixtures.msg("Alice Ex", 1_605_000_003_000),                                   // nothing left in the export: skipped
            MetaJSONFixtures.msg("Test Me", 1_605_000_002_000, share: "https://ig.example.invalid/p/abc/"),
            MetaJSONFixtures.msg("Alice Ex", 1_605_000_001_234, "it\u{2019}s here", reactions: [("\u{2764}\u{FE0F}", "Test Me")]),
        ])], media: [rel: Fixtures.blob(9)])
        // a thread where the owner never wrote still names the owner among its participants
        MetaJSONFixtures.writeThread(root: ex, folder: "bob_2", pages: [MetaJSONFixtures.page(participants: ["Bob Ex", "Test Me"], title: "Bob Ex", [
            MetaJSONFixtures.msg("Bob Ex", 1_605_000_100_000, "yo"),
        ])])
        let r = try MetaImporter.importExport(at: ex, service: .instagram, into: t.db, root: t.root)
        #expect(r.me == "Test Me")
        #expect(r.stats.inserted == 5 && r.stats.emptySkipped == 1 && r.stats.attachments == 1 && r.stats.reactions == 1 && r.stats.badDate == 0)
        #expect(try q(t.db, "SELECT ts_ms FROM message WHERE body = 'it\u{2019}s here'") == 1_605_000_001_234)
        #expect(try qs(t.db, "SELECT body FROM message WHERE ts_ms = 1605000002000") == "https://ig.example.invalid/p/abc/")   // the link, never the caption
        #expect(try qs(t.db, "SELECT kind || ':' || note FROM message WHERE ts_ms = 1605000005000") == "system:Alice Ex liked a message")
        #expect(try q(t.db, "SELECT count(*) FROM reaction WHERE by_me = 1") == 1)
        #expect(try q(t.db, "SELECT count(*) FROM thread WHERE is_group = 0") == 2)
        // exact times need no time rule: none is written for a JSON-only export
        #expect(try qs(t.db, "SELECT value FROM meta WHERE key = 'instagram.time_rule'") == nil)
        #expect(try ArchiveVerifier.run(db: t.db, root: t.root).passed)
    }

    @Test func aJSONCopyOfAnHTMLImportedThreadIsHeldWithinThePrintedMinute() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let html = Fixtures.tempDir("ightml"); defer { try? FileManager.default.removeItem(at: html) }
        MetaFixtures.writeThread(root: html, activity: "your_instagram_activity", folder: "alice_1", pages: [
            MetaFixtures.igPage(title: "Alice Ex", [
                .init(sender: "Test Me", text: "", time: "Jan 06, 2007 3:22 pm", shareLink: "https://ig.example.invalid/p/abc/"),
                .init(sender: "Alice Ex", text: "hello", time: "Jan 06, 2007 3:20 pm"),
            ]),
        ])
        try MetaImporter.importExport(at: html, service: .instagram, into: t.db, root: t.root, options: MetaImportOptions(me: "Test Me"))
        // the JSON export prints the same two 41 s and 59 s into their minutes, and one message HTML never had
        let base = MetaFixtures.ms("2007-01-06T23:20:00Z")
        let json = Fixtures.tempDir("igjson"); defer { try? FileManager.default.removeItem(at: json) }
        MetaJSONFixtures.writeThread(root: json, folder: "alice_1", pages: [MetaJSONFixtures.page(participants: ["Alice Ex", "Test Me"], title: "Alice Ex", [
            MetaJSONFixtures.msg("Alice Ex", base + 3 * 60_000, "new one"),
            MetaJSONFixtures.msg("Test Me", base + 2 * 60_000 + 59_000, share: "https://ig.example.invalid/p/abc/"),
            MetaJSONFixtures.msg("Alice Ex", base + 41_000, "hello"),
        ])])
        let r = try MetaImporter.importExport(at: json, service: .instagram, into: t.db, root: t.root, options: MetaImportOptions(me: "Test Me"))
        #expect(r.stats.inserted == 1 && r.stats.duplicates == 2)
        #expect(try q(t.db, "SELECT count(*) FROM message WHERE canonical_id IS NULL") == 3)
        #expect(try q(t.db, "SELECT count(*) FROM thread") == 1)
        // a minute is the limit: the same words two minutes on are a new message
        let late = Fixtures.tempDir("igjson2"); defer { try? FileManager.default.removeItem(at: late) }
        MetaJSONFixtures.writeThread(root: late, folder: "alice_1", pages: [MetaJSONFixtures.page(participants: ["Alice Ex", "Test Me"], title: "Alice Ex", [
            MetaJSONFixtures.msg("Alice Ex", base + 2 * 60_000 + 1, "hello"),
        ])])
        #expect(try MetaImporter.importExport(at: late, service: .instagram, into: t.db, root: t.root, options: MetaImportOptions(me: "Test Me")).stats.inserted == 1)
    }

    @Test func aFolderWithBothFormatsIsReadFromItsHTMLPages() throws {
        let ex = Fixtures.tempDir("igboth"); defer { try? FileManager.default.removeItem(at: ex) }
        let dir = MetaFixtures.writeThread(root: ex, activity: "your_instagram_activity", folder: "alice_1", pages: [
            MetaFixtures.igPage(title: "Alice Ex", [.init(sender: "Alice Ex", text: "hello", time: "Jan 06, 2007 3:20 pm")]),
        ])
        try MetaJSONFixtures.page(participants: ["Alice Ex", "Test Me"], title: "Alice Ex", []).write(to: dir.appendingPathComponent("message_1.json"))
        let folders = MetaImporter.enumerate(service: .instagram, exportRoot: ex)
        #expect(folders.count == 1 && folders[0].files.map(\.lastPathComponent) == ["message_1.html"])
    }
}

@Suite struct MetaSeparateAccountTests {
    /// The archive owner's own export first (his thread with the account), then the account's export.
    func setUp(_ t: TestArchive) throws -> URL {
        let mine = Fixtures.tempDir("igmine")
        MetaFixtures.writeThread(root: mine, activity: "your_instagram_activity", folder: "acctname_9", pages: [
            MetaFixtures.igPage(title: "Acct Name", [
                .init(sender: "Test Me", text: "", time: "Jan 06, 2007 3:22 pm", shareLink: "https://ig.example.invalid/p/abc/"),
            ]),
        ])
        MetaFixtures.writeThread(root: mine, activity: "your_instagram_activity", folder: "alice_1", pages: [
            MetaFixtures.igPage(title: "Alice Ex", [.init(sender: "Alice Ex", text: "to me", time: "Jan 05, 2007 3:20 pm")]),
        ])
        try MetaImporter.importExport(at: mine, service: .instagram, into: t.db, root: t.root, options: MetaImportOptions(me: "Test Me"))
        try? FileManager.default.removeItem(at: mine)
        // a username the owner's import inferred: the account's import must leave the table alone
        try t.db.exec("INSERT INTO handle_username(handle_id, username, confidence, method) SELECT id, 'alice.ex', 'high', 'title-exact' FROM handle WHERE normalized = 'ig:alice ex'")

        let base = MetaFixtures.ms("2007-01-06T23:22:00Z")
        let ex = Fixtures.tempDir("igacct")
        MetaJSONFixtures.writeThread(root: ex, folder: "alice_1", pages: [MetaJSONFixtures.page(participants: ["Alice Ex", "Acct Name"], title: "Alice Ex", [
            MetaJSONFixtures.msg("Acct Name", base + 120_000, "Liked a message"),
            MetaJSONFixtures.msg("Acct Name", base + 60_000, "we brewed it", reactions: [("\u{2764}\u{FE0F}", "Alice Ex")]),
            MetaJSONFixtures.msg("Alice Ex", base, "is it ready?"),
        ])])
        MetaJSONFixtures.writeThread(root: ex, folder: "testme_9", pages: [MetaJSONFixtures.page(participants: ["Test Me", "Acct Name"], title: "Test Me", [
            MetaJSONFixtures.msg("Test Me", base + 12_345, share: "https://ig.example.invalid/p/abc/"),
        ])])
        MetaJSONFixtures.writeThread(root: ex, category: "message_requests", folder: "bob_3", pages: [MetaJSONFixtures.page(participants: ["Bob Ex", "Acct Name"], title: "Bob Ex", [
            MetaJSONFixtures.msg("Bob Ex", base + 300_000, "hi account"),
        ])])
        return ex
    }

    @Test func theAccountsMessagesAreItsOwnNeverMineAndItsThreadsNeverJoinMine() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let ex = try setUp(t); defer { try? FileManager.default.removeItem(at: ex) }
        let before = try q(t.db, "SELECT count(*) FROM message")
        var o = MetaImportOptions()
        o.separateAccount = "acct_name"
        let r = try MetaImporter.importExport(at: ex, service: .instagram, into: t.db, root: t.root, options: o)
        #expect(r.me == "Test Me" && r.accountOwner == "Acct Name")
        #expect(r.stats.inserted == 4 && r.stats.duplicates == 1)
        // nothing the account wrote is mine
        #expect(try q(t.db, "SELECT count(*) FROM message WHERE id > \(before) AND is_from_me = 1") == 1)       // only my own share, held
        #expect(try q(t.db, """
            SELECT count(*) FROM message m JOIN handle h ON h.id = m.sender_handle_id
            WHERE m.id > \(before) AND h.normalized = 'ig:acct name' AND m.is_from_me = 0
            """) == 2)
        #expect(try qs(t.db, "SELECT external_id FROM thread WHERE id = (SELECT thread_id FROM message WHERE body = 'is it ready?')") == "acct_name/1")
        #expect(try qs(t.db, "SELECT note FROM message WHERE note LIKE '%liked a message'") == "Acct Name liked a message")
        #expect(try q(t.db, "SELECT count(*) FROM reaction r JOIN handle h ON h.id = r.actor_handle_id WHERE h.normalized = 'ig:alice ex'") == 1)
        // its chat with Alice is a thread of the two of them, apart from my own one-to-one with her
        #expect(try q(t.db, "SELECT count(*) FROM message WHERE body = 'to me' AND thread_id = (SELECT thread_id FROM message WHERE body = 'is it ready?')") == 0)
        #expect(try qs(t.db, "SELECT title || '|' || is_group FROM thread WHERE id = (SELECT thread_id FROM message WHERE body = 'is it ready?')") == "Alice Ex (acct_name)|1")
        #expect(try qs(t.db, "SELECT origin || '/' || hidden FROM thread WHERE id = (SELECT thread_id FROM message WHERE body = 'hi account')") == "requests/1")
        // my own thread with the account is the one my export made, and my share in it is held, not written twice
        #expect(try q(t.db, "SELECT count(*) FROM thread WHERE key = 'ig:acct name'") == 1)
        #expect(try q(t.db, "SELECT count(*) FROM message WHERE body = 'https://ig.example.invalid/p/abc/' AND canonical_id IS NULL") == 1)
        // the owner's stored name and the usernames stay as they were
        #expect(try qs(t.db, "SELECT value FROM meta WHERE key = 'instagram.me'") == "Test Me")
        #expect(try q(t.db, "SELECT count(*) FROM handle_username") == 1 && r.usernames == nil)
        #expect(try ArchiveVerifier.run(db: t.db, root: t.root).passed)
        // a second run is the same import: nothing new
        #expect(try MetaImporter.importExport(at: ex, service: .instagram, into: t.db, root: t.root, options: o).status == .alreadyImported)
    }

    @Test func itNeedsToKnowWhoIAmAndRefusesMyOwnExport() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let ex = Fixtures.tempDir("igacct"); defer { try? FileManager.default.removeItem(at: ex) }
        MetaJSONFixtures.writeThread(root: ex, folder: "alice_1", pages: [MetaJSONFixtures.page(participants: ["Alice Ex", "Acct Name"], title: "Alice Ex", [
            MetaJSONFixtures.msg("Acct Name", 1_605_000_000_000, "hi"),
        ])])
        MetaJSONFixtures.writeThread(root: ex, folder: "bob_2", pages: [MetaJSONFixtures.page(participants: ["Bob Ex", "Acct Name"], title: "Bob Ex", [
            MetaJSONFixtures.msg("Bob Ex", 1_605_000_000_000, "hi"),
        ])])
        var o = MetaImportOptions()
        o.separateAccount = "acct_name"
        #expect(throws: ArchiveError.self) { try MetaImporter.importExport(at: ex, service: .instagram, into: t.db, root: t.root, options: o) }
        o.me = "Acct Name"
        #expect(throws: ArchiveError.self) { try MetaImporter.importExport(at: ex, service: .instagram, into: t.db, root: t.root, options: o) }
        #expect(try q(t.db, "SELECT count(*) FROM message") == 0)
    }
}
