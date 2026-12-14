import Testing
import Foundation
@testable import ArchiveCore

/// Synthetic Gmail Chats mbox and Google Chat Takeout (example.com / example.org addresses, invented text and dates), shaped like Takeout exports.
enum GChatFixtures {
    static let me = "owner@example.com"
    /// The fixtures' clock: one made-up instant, half a second past, and every other time an offset from it.
    static let base = Date(timeIntervalSince1970: 981_173_106)
    static let t0: Int64 = 981_173_106_500

    /// A time as Takeout prints it, `offset` seconds after `base`.
    static func date(_ offset: Int) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "EEEE, MMMM d, yyyy 'at' h:mm:ss a 'UTC'"
        return f.string(from: base.addingTimeInterval(Double(offset)))
    }
    static func ms(_ offset: Int) -> Int64 { Int64(base.timeIntervalSince1970 + Double(offset)) * 1000 }
    static let day = 86_400

    static func stanza(from: String, to: String, ms: Int64, body: String?, extra: String = "", attrs: String = "") -> String {
        "<cli:message from=\"\(from)\" to=\"\(to)\" \(attrs) xmlns:cli=\"jabber:client\">" + (body.map { "<cli:body>\($0)</cli:body>" } ?? "")
            + extra + "<time ms=\"\(ms)\" xmlns=\"google:timestamp\"/></cli:message>"
    }

    static func chatEntry(id: Int, from: String, subject: String, _ stanzas: [String], qp: Bool = false) -> String {
        let xml = "<con:conversation xmlns:con=\"google:archive:conversation\">" + stanzas.joined() + "</con:conversation>"
        let part = qp ? xml.replacingOccurrences(of: "=", with: "=3D") : xml
        return """
        From \(id)@xxx Sat Feb 03 04:05:06 +0000 2001\r
        X-GM-THRID: \(id)\r
        X-Gmail-Labels: Chat\r
        From: \(from)\r
        To: \(me)\r
        Subject: \(subject)\r
        Content-Type: multipart/alternative; boundary="----=_Part_\(id)"\r
        \r
        ------=_Part_\(id)\r
        Content-Type: text/xml; charset=utf-8\r
        Content-Transfer-Encoding: \(qp ? "quoted-printable" : "7bit")\r
        \r
        \(part)\r
        ------=_Part_\(id)\r
        Content-Type: text/html; charset=utf-8\r
        \r
        <SPAN>ignored</SPAN>\r
        ------=_Part_\(id)--\r
        \r

        """
    }

    static func mbox(_ dir: URL) throws -> URL {
        let room = "private-chat-0000-1111@groupchat.google.com"
        var s = ""
        s += chatEntry(id: 1, from: "Alice Example <alice@example.org>", subject: "Chat with Alice Example", [
            stanza(from: "alice@example.org", to: me, ms: t0, body: "hi there"),
            stanza(from: me, to: "alice@example.org/gmail.ABC", ms: t0 + 5_000, body: "hey &amp; hello"),
            stanza(from: me, to: "alice@example.org/gmail.ABC", ms: t0 + 5_000, body: "hey &amp; hello"),   // the same stanza twice
            stanza(from: "alice@example.org", to: me, ms: t0 + 9_000, body: nil, extra: "<gap xmlns=\"google:archive:conversation\"/>"),
            stanza(from: "alice@example.org", to: me, ms: t0 + 9_500, body: nil),                              // a typing notice
            stanza(from: me, to: "alice@example.org", ms: t0 + 10_000, body: "Owner is inviting you to use Google voice and video chat.",
                   extra: "<invitation xmlns=\"google:vav\"/>"),
        ])
        s += chatEntry(id: 2, from: "Room <\(room)>", subject: "Chat with Bob, Carol", [
            stanza(from: room, to: me, ms: t0 + 60_000, body: "You've been invited to this chat room!", extra: "<x xmlns=\"http://jabber.org/protocol/muc#user\"/>",
                   attrs: "type=\"groupchat\" jid=\"bob@example.org\""),
            stanza(from: room + "/aa11", to: me, ms: t0 + 61_000, body: "group hi", attrs: "type=\"groupchat\" jid=\"bob@example.org\""),
            stanza(from: room + "/bb22", to: me, ms: t0 + 62_000, body: "carol here", attrs: "type=\"groupchat\" jid=\"carol@example.org/x\""),
            stanza(from: room + "/cc33", to: me, ms: t0 + 63_000, body: "me in the room", attrs: "type=\"groupchat\" jid=\"\(me)/gmail.1\""),
        ], qp: true)
        s += chatEntry(id: 3, from: "Dan Plus <no-reply@plus.google.com>", subject: "Chat with Dan Plus", [
            stanza(from: "dan123@public.talk.google.com", to: "mine999@public.talk.google.com", ms: t0 + 120_000, body: "from google plus",
                   attrs: "xmlns:int=\"google:internal\" int:from-name=\"Dan Plus\""),
            stanza(from: me, to: "dan123@public.talk.google.com/D0000", ms: t0 + 121_000, body: "answer"),
            // Between two Google+ ids, neither the owner's: dan123 sends elsewhere, so it is never learned as the owner's.
            stanza(from: "eve777@public.talk.google.com", to: "dan123@public.talk.google.com", ms: t0 + 122_000, body: "not for the owner"),
        ])
        s += """
        From 4@xxx Sat Feb 03 04:05:06 +0000 2001\r
        From: Alice Example <alice@example.org>\r
        To: \(me)\r
        Subject: Re: Chat with Alice Example\r
        Content-Type: text/plain\r
        \r
        an email reply, not a chat\r
        From the start of a line inside an email body\r
        \r

        """
        let f = dir.appendingPathComponent("Takeout/Mail/Chat.mbox")
        try s.write(to: f.createdParent(), atomically: false, encoding: .utf8)
        return f
    }

    static func json(_ o: Any) throws -> Data { try JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted]) }
    static func user(_ name: String, _ email: String?, bot: Bool = false) -> [String: Any] {
        var u: [String: Any] = ["name": name, "user_type": bot ? "Bot" : "Human"]
        if let email { u["email"] = email }
        return u
    }

    /// A Takeout `Google Chat` folder: alice's DM (one message both exports carry), a Space, a DM with a deleted account, a bot DM.
    static func takeout(_ dir: URL) throws -> URL {
        let base = dir.appendingPathComponent("Takeout/Google Chat")
        let fm = FileManager.default
        func write(_ rel: String, _ data: Data) throws { try data.write(to: base.appendingPathComponent(rel).createdParent()) }
        try write("Users/User 1/user_info.json", try json(["user": user("Owner", "Owner@Example.com")]))
        let mine = user("Owner", "Owner@Example.com"), alice = user("Alice Example", "alice@example.org")
        try write("Groups/DM aaa/group_info.json", try json(["members": [alice, mine]]))
        try write("Groups/DM aaa/messages.json", try json(["messages": [
            // The mbox's first message, printed to the second: held.
            ["creator": alice, "created_date": date(0), "text": "hi there", "message_id": "aaa/1/1"],
            ["creator": mine, "created_date": date(400 * day), "text": "later on hangouts", "message_id": "aaa/2/2",
             "reactions": [["emoji": ["unicode": "👍"], "reactor_emails": ["alice@example.org"]]]],
            ["creator": alice, "created_date": date(400 * day + 60), "message_id": "aaa/3/3",
             "attached_files": [["original_name": "shot.png", "export_name": "File-shot.png"]]],
            ["creator": alice, "created_date": date(400 * day + 120), "text": "again", "message_id": "aaa/4/4",
             "attached_files": [["original_name": "shot.png", "export_name": "File-shot.png"]]],
            ["creator": alice, "created_date": date(400 * day + 180), "message_id": "aaa/5/5",
             "attached_files": [["original_name": "Photo 1: front.jpg", "export_name": "File-Photo 1: front.jpg"],
                                ["original_name": "gone.pdf", "export_name": "File-gone.pdf"]]],
            ["creator": alice, "updated_date": date(900 * day + 900), "text": "edited text", "message_id": "aaa/6/6",
             "previous_message_versions": [["created_date": date(900 * day), "text": "first text"]],
             "quoted_message_metadata": ["creator": mine, "text": "what I said"]],
            ["creator": alice, "created_date": date(900 * day + 3_600), "message_id": "aaa/7/7",
             "annotations": [["gsuite_integration_metadata": ["call_data": ["call_status": "CALL_ENDED"]]]]],
            ["creator": alice, "created_date": date(900 * day + 3_660), "message_id": "aaa/8/8"],
        ]]))
        try Data("png one".utf8).write(to: base.appendingPathComponent("Groups/DM aaa/File-shot.png"))
        try Data("png two".utf8).write(to: base.appendingPathComponent("Groups/DM aaa/File-shot(1).png"))
        try Data("jpeg".utf8).write(to: base.appendingPathComponent("Groups/DM aaa/File-Photo 1_ front.jpg"))
        let bob = user("Bob", "bob@example.org"), carol = user("Carol", "carol@example.org")
        try write("Groups/Space SSS/group_info.json", try json(["name": "Group Chat", "members": [bob, carol, mine]]))
        try write("Groups/Space SSS/messages.json", try json(["messages": [
            ["creator": bob, "created_date": date(200 * day), "text": "space hello", "message_id": "SSS/1/1"],
            ["creator": mine, "created_date": date(200 * day + 5), "text": "me too", "message_id": "SSS/2/2"],
        ]]))
        try write("Groups/DM ddd/group_info.json", try json(["members": [mine]]))
        try write("Groups/DM ddd/messages.json", try json(["messages": [
            ["creator": user("Deleted User", nil), "created_date": date(700 * day), "text": "from a deleted account", "message_id": "ddd/1/1"],
            ["creator": mine, "created_date": date(700 * day + 60), "text": "reply to them", "message_id": "ddd/2/2"],
        ]]))
        try write("Groups/DM bbb/group_info.json", try json(["members": [mine, user("Example Bot", nil, bot: true)]]))
        try write("Groups/DM bbb/messages.json", try json(["messages": [
            ["creator": user("Example Bot", nil, bot: true), "created_date": date(800 * day), "message_id": "bbb/1/1"],
        ]]))
        try write("Groups/DM eee/group_info.json", try json(["members": [mine, user("Empty", "empty@example.org")]]))
        try write("Groups/DM eee/messages.json", try json(["messages": [] as [Any]]))
        _ = fm
        return base
    }

    /// One mbox entry holding `stanzas`, in its own folder.
    static func smallMbox(_ dir: URL, _ name: String, _ stanzas: [String]) throws -> URL {
        let f = dir.appendingPathComponent(name + "/Chat.mbox")
        try chatEntry(id: 9, from: "Someone <someone@example.org>", subject: "Chat", stanzas).write(to: f.createdParent(), atomically: false, encoding: .utf8)
        return f
    }

    /// A Takeout folder with the owner's user_info and the given groups ("DM x" / "Space y": members besides the owner, messages).
    static func smallTakeout(_ dir: URL, _ name: String, _ groups: [(String, [[String: Any]], [[String: Any]])]) throws -> URL {
        let base = dir.appendingPathComponent(name + "/Google Chat")
        func write(_ rel: String, _ data: Data) throws { try data.write(to: base.appendingPathComponent(rel).createdParent()) }
        let mine = user("Owner", me)
        try write("Users/User 1/user_info.json", try json(["user": mine]))
        for (group, others, messages) in groups {
            try write("Groups/\(group)/group_info.json", try json(["members": others + [mine]]))
            try write("Groups/\(group)/messages.json", try json(["messages": messages]))
        }
        return base
    }

    static func message(_ from: [String: Any], _ second: Int, _ text: String, id: String? = nil, file: String? = nil) -> [String: Any] {
        var m: [String: Any] = ["creator": from, "created_date": date(second), "text": text]
        if let id { m["message_id"] = id }
        if let file { m["attached_files"] = [["original_name": file, "export_name": "File-" + file]] }
        return m
    }
}

@Suite struct GoogleChatImportTests {
    @Test func mboxChatsRoomsGooglePlusAndEmails() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let mbox = try GChatFixtures.mbox(t.dir)
        let ledger = t.dir.appendingPathComponent("mbox.tsv")
        let r = try GoogleChatImporter.importMbox(at: mbox, into: t.db, origin: "host:/x/Chat.mbox", me: [GChatFixtures.me], ledger: ledger,
                                                  allowIncomplete: true)
        let s = r.stats
        #expect(r.status == .imported)
        #expect(s.entries == 4 && s.emailsLeftOut == 1 && s.unreadable == 0 && s.messages == 13 && s.leftOutNotMine == 1)
        // alice: hi, hey (once), the vav line; room: 3 lines; Google+: 2.
        #expect(s.inserted == 8 && s.system == 1 && s.repeatsInFile == 1 && s.leftOutGap == 1 && s.leftOutEmpty == 1 && s.leftOutRoomNotice == 1)
        #expect(r.me.contains("mine999@public.talk.google.com") && !r.me.contains("dan123@public.talk.google.com"))
        #expect(try t.db.scalarString("SELECT body FROM message WHERE body LIKE 'hey%'") == "hey & hello")
        #expect(try t.db.scalarInt("SELECT is_from_me FROM message WHERE body = 'hey & hello'") == 1)
        #expect(try t.db.scalarString("SELECT kind || '|' || note FROM message WHERE kind = 'system'") == "system|Owner is inviting you to use Google voice and video chat.")
        // One 1:1 thread for alice, keyed by her gchat handle, service gchat.
        #expect(try t.db.scalarString("SELECT t.key || '|' || t.service || '|' || t.origin || '|' || t.is_group FROM thread t JOIN message m ON m.thread_id = t.id WHERE m.body = 'hi there'")
                == "gchat:alice@example.org|gchat|dm|0")
        #expect(try t.db.scalarString("SELECT h.kind FROM message m JOIN handle h ON h.id = m.sender_handle_id WHERE m.body = 'hi there'") == "gchat-user")
        #expect(try t.db.scalarString("SELECT name FROM contact_name c JOIN handle h ON h.id = c.handle_id WHERE h.normalized = 'gchat:alice@example.org'") == "Alice Example")
        // The room: a group thread with bob and carol as members; the owner's line is theirs.
        let room = try t.db.scalarInt("SELECT thread_id FROM message WHERE body = 'group hi'")
        #expect(try t.db.scalarString("SELECT key || '|' || service || '|' || origin || '|' || is_group || '|' || external_id FROM thread WHERE id = \(room)")
                == "gchat-room:private-chat-0000-1111@groupchat.google.com|gchat|group|1|private-chat-0000-1111@groupchat.google.com")
        #expect(try t.db.scalarString("SELECT group_concat(h.normalized, ',') FROM (SELECT h.normalized FROM thread_member tm JOIN handle h ON h.id = tm.handle_id WHERE tm.thread_id = \(room) ORDER BY 1) h")
                == "gchat:bob@example.org,gchat:carol@example.org")
        #expect(try t.db.scalarInt("SELECT is_from_me FROM message WHERE body = 'me in the room'") == 1)
        #expect(try t.db.scalarString("SELECT h.normalized FROM message m JOIN handle h ON h.id = m.sender_handle_id WHERE m.body = 'carol here'") == "gchat:carol@example.org")
        // Google+ ids: Dan's thread, named from int:from-name; the reply goes there.
        #expect(try t.db.scalarInt("SELECT count(DISTINCT thread_id) FROM message WHERE body IN ('from google plus', 'answer')") == 1)
        #expect(try t.db.scalarString("SELECT name FROM contact_name c JOIN handle h ON h.id = c.handle_id WHERE h.normalized = 'gchat:dan123@public.talk.google.com'") == "Dan Plus")
        #expect(try t.db.scalarInt("SELECT ts_ms FROM message WHERE body = 'hi there'") == GChatFixtures.t0)
        // Ledger: one line per stanza and per email; written ids are the database's.
        let lines = try String(contentsOf: ledger, encoding: .utf8).split(separator: "\n").dropFirst().map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
        #expect(lines.count == 14 && lines.filter { $0[5] == "left-out-email" }.count == 1)
        let written = Set(lines.compactMap { $0[5] == "new" ? Int64($0[8]) : nil })
        var inDB = Set<Int64>()
        let st = try t.db.prepare("SELECT id FROM message WHERE source_id = \(r.sourceID)")
        while try st.step() { inDB.insert(st.int(0)) }
        #expect(written == inDB && written.count == 8)
        // It left a stranger's line out, so a later run reads it again: refused unless allowed, and nothing is written twice.
        #expect(throws: (any Error).self) { try GoogleChatImporter.importMbox(at: mbox, into: t.db, me: [GChatFixtures.me]) }
        let again = try GoogleChatImporter.importMbox(at: mbox, into: t.db, me: [GChatFixtures.me], allowIncomplete: true)
        #expect(again.status == .imported && again.stats.inserted == 0 && again.stats.heldMatches == 8)
        #expect(try t.db.scalarInt("SELECT count(*) FROM message") == 8)
        #expect(throws: (any Error).self) { try GoogleChatImporter.importMbox(at: mbox, into: t.db, me: []) }
    }

    @Test func takeoutAfterMboxHoldsTheSharedMessageAndStoresFiles() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        _ = try GoogleChatImporter.importMbox(at: try GChatFixtures.mbox(t.dir), into: t.db, me: [GChatFixtures.me], allowIncomplete: true)
        let folder = try GChatFixtures.takeout(t.dir)
        let before = try t.db.scalarInt("SELECT count(*) FROM message")
        // A dry run writes nothing, no media either.
        let dry = try GoogleChatImporter.importTakeout(at: folder.deletingLastPathComponent(), into: t.db, root: t.root, me: [], dryRun: true)
        #expect(dry.status == .dryRun && dry.stats.inserted == 10)
        #expect(try t.db.scalarInt("SELECT count(*) FROM message") == before)
        #expect(try t.db.scalarInt("SELECT count(*) FROM source WHERE kind = 'google-chat-takeout'") == 0)
        let mediaAfterDry = (try? FileManager.default.subpathsOfDirectory(atPath: t.root.mediaURL.path)) ?? []
        #expect(mediaAfterDry.isEmpty)

        let r = try GoogleChatImporter.importTakeout(at: folder, into: t.db, root: t.root, me: [])
        let s = r.stats
        #expect(r.status == .imported && r.me == ["owner@example.com"])
        #expect(s.entries == 5 && s.messages == 13)
        #expect(s.heldMatches == 1 && s.leftOutBot == 1 && s.leftOutEmpty == 1)
        #expect(s.inserted == 10 && s.system == 1 && s.reactions == 1)
        #expect(s.attachments == 3 && s.attachmentsMissing == 1 && s.mediaNewFiles == 3)
        // The message both exports carry sits once in alice's thread; the later ones join that thread.
        let alice = try t.db.scalarInt("SELECT id FROM thread WHERE key = 'gchat:alice@example.org'")
        #expect(try t.db.scalarInt("SELECT count(*) FROM message WHERE body = 'hi there'") == 1)
        #expect(try t.db.scalarInt("SELECT thread_id FROM message WHERE body = 'later on hangouts'") == alice)
        #expect(try t.db.scalarInt("SELECT ts_ms FROM message WHERE body = 'later on hangouts'") == GChatFixtures.ms(400 * GChatFixtures.day))
        #expect(try t.db.scalarString("SELECT emoji FROM reaction r JOIN message m ON m.id = r.message_id WHERE m.body = 'later on hangouts'") == "👍")
        // Files: the second "shot.png" is File-shot(1).png; ':' became '_'; the missing one is named in the body.
        #expect(try t.db.scalarInt("SELECT count(DISTINCT sha256) FROM attachment WHERE filename = 'shot.png'") == 2)
        #expect(try t.db.scalarString("SELECT body FROM message WHERE source_key = 'gchat-takeout:DM aaa:aaa/5/5'") == "[file not in the export: gone.pdf]")
        let p = try t.db.scalarString("SELECT media_path FROM attachment WHERE filename LIKE 'Photo 1%'") ?? ""
        #expect(FileManager.default.fileExists(atPath: t.root.resolve(relativePath: p).path))
        // Edited: the first version's time, the current text, the quote above it.
        #expect(try t.db.scalarString("SELECT body FROM message WHERE source_key = 'gchat-takeout:DM aaa:aaa/6/6'") == "> Owner: what I said\nedited text")
        #expect(try t.db.scalarInt("SELECT ts_ms FROM message WHERE source_key = 'gchat-takeout:DM aaa:aaa/6/6'") == GChatFixtures.ms(900 * GChatFixtures.day))
        #expect(try t.db.scalarString("SELECT kind || '|' || note FROM message WHERE source_key = 'gchat-takeout:DM aaa:aaa/7/7'") == "call|Google Chat call")
        // The Space is a group thread of its own; the deleted account is one person for its DM.
        #expect(try t.db.scalarString("SELECT t.key || '|' || t.origin || '|' || t.external_id FROM thread t JOIN message m ON m.thread_id = t.id WHERE m.body = 'space hello'")
                == "gchat-space:SSS|group|SSS")
        #expect(try t.db.scalarInt("SELECT is_from_me FROM message WHERE body = 'me too'") == 1)
        #expect(try t.db.scalarString("SELECT t.key FROM thread t JOIN message m ON m.thread_id = t.id WHERE m.body = 'reply to them'") == "gchat:deleted:ddd")
        #expect(try t.db.scalarString("SELECT h.normalized FROM message m JOIN handle h ON h.id = m.sender_handle_id WHERE m.body = 'from a deleted account'") == "gchat:deleted:ddd")
        #expect(try GoogleChatImporter.importTakeout(at: folder, into: t.db, root: t.root).status == .alreadyImported)
    }

    func mediaFiles(_ t: TestArchive) -> [String] {
        ((try? FileManager.default.subpathsOfDirectory(atPath: t.root.mediaURL.path)) ?? []).filter { $0.contains(".") }
    }

    @Test func aWrongOwnerOrAnUnreadConversationWritesNothing() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let mbox = try GChatFixtures.mbox(t.dir)
        // An address that is nowhere in the export.
        #expect(throws: (any Error).self) { try GoogleChatImporter.importMbox(at: mbox, into: t.db, me: ["typo@example.com"], allowIncomplete: true) }
        // A contact's address: every other conversation is then neither from nor to "you".
        #expect(throws: (any Error).self) { try GoogleChatImporter.importMbox(at: mbox, into: t.db, me: ["alice@example.org"]) }
        let dry = try GoogleChatImporter.importMbox(at: mbox, into: t.db, me: ["alice@example.org"], dryRun: true)
        #expect(dry.stats.incomplete && dry.stats.leftOutNotMine > 1)
        #expect(try t.db.scalarInt("SELECT count(*) FROM message") == 0)
        #expect(try t.db.scalarInt("SELECT count(*) FROM source") == 0)

        // A Takeout conversation whose JSON does not parse: refused, and no attachment is left in the media store.
        let a = GChatFixtures.user("A", "a@example.org")
        let folder = try GChatFixtures.smallTakeout(t.dir, "broken", [("DM a", [a], [GChatFixtures.message(a, 1, "x", id: "a/1", file: "p.png")]),
                                                                     ("DM z", [a], [])])
        try Data("png".utf8).write(to: folder.appendingPathComponent("Groups/DM a/File-p.png"))
        try Data("{not json".utf8).write(to: folder.appendingPathComponent("Groups/DM z/messages.json"))
        #expect(throws: (any Error).self) { try GoogleChatImporter.importTakeout(at: folder, into: t.db, root: t.root) }
        #expect(mediaFiles(t).isEmpty)
        #expect(try t.db.scalarInt("SELECT count(*) FROM message") == 0)
        let allowed = try GoogleChatImporter.importTakeout(at: folder, into: t.db, root: t.root, allowIncomplete: true)
        #expect(allowed.stats.inserted == 1 && allowed.stats.unreadable == 1 && mediaFiles(t).count == 1)
    }

    @Test func anExportImportedForOneOwnerIsNotImportedForAnother() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let mbox = try GChatFixtures.smallMbox(t.dir, "two", [
            GChatFixtures.stanza(from: "alice@example.org", to: GChatFixtures.me, ms: GChatFixtures.t0, body: "hello"),
        ])
        _ = try GoogleChatImporter.importMbox(at: mbox, into: t.db, me: [GChatFixtures.me])
        #expect(try GoogleChatImporter.importMbox(at: mbox, into: t.db, me: [GChatFixtures.me]).status == .alreadyImported)
        #expect(throws: (any Error).self) { try GoogleChatImporter.importMbox(at: mbox, into: t.db, me: ["alice@example.org"]) }
        #expect(try t.db.scalarInt("SELECT count(*) FROM message") == 1)
    }

    @Test func aThirdPartysGooglePlusIDIsNotTakenAsTheOwners() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let plus = "@public.talk.google.com"
        let mbox = try GChatFixtures.smallMbox(t.dir, "plus", [
            GChatFixtures.stanza(from: "eve7" + plus, to: "zed5" + plus, ms: GChatFixtures.t0, body: "between others"),
            GChatFixtures.stanza(from: GChatFixtures.me, to: "dan1" + plus, ms: GChatFixtures.t0 + 1_000, body: "to dan"),
            GChatFixtures.stanza(from: "dan1" + plus, to: "mine9" + plus, ms: GChatFixtures.t0 + 2_000, body: "to me"),
        ])
        let r = try GoogleChatImporter.importMbox(at: mbox, into: t.db, me: [GChatFixtures.me], allowIncomplete: true)
        #expect(r.inferred == ["mine9" + plus] && r.stats.leftOutNotMine == 1 && r.stats.inserted == 2)
    }

    @Test func differentMessagesAreNotHeldAsOne() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let a = GChatFixtures.user("A", "a@example.org"), b = GChatFixtures.user("B", "b@example.org")
        let first = try GChatFixtures.smallTakeout(t.dir, "first", [
            ("DM a", [a], [GChatFixtures.message(a, 1, "ok", id: "a/1"), GChatFixtures.message(a, 5, "no id here")]),
            ("Space s", [a, b], [GChatFixtures.message(a, 1, "yes")]),
        ])
        #expect(try GoogleChatImporter.importTakeout(at: first, into: t.db, root: t.root).stats.inserted == 3)
        let second = try GChatFixtures.smallTakeout(t.dir, "second", [
            // the same id again (held), the same words a second later under another id (kept), an id-less line in another DM (kept)
            ("DM a", [a], [GChatFixtures.message(a, 1, "ok", id: "a/1"), GChatFixtures.message(a, 2, "ok", id: "a/2")]),
            ("DM b", [b], [GChatFixtures.message(b, 5, "something else")]),
            // the same words in the same second from the other member of a group (kept)
            ("Space s", [a, b], [GChatFixtures.message(b, 1, "yes")]),
        ])
        let s = try GoogleChatImporter.importTakeout(at: second, into: t.db, root: t.root).stats
        #expect(s.inserted == 3 && s.heldMatches == 1)

        // Two senders, one room, the same millisecond and words; and the same sender and millisecond in another room.
        let room = "private-chat-1@groupchat.google.com", other = "private-chat-2@groupchat.google.com"
        func line(_ room: String, _ who: String) -> String {
            GChatFixtures.stanza(from: room + "/x", to: GChatFixtures.me, ms: GChatFixtures.t0, body: "same",
                                 attrs: "type=\"groupchat\" jid=\"\(who)\"")
        }
        let mbox = try GChatFixtures.smallMbox(t.dir, "rooms", [line(room, "a@example.org"), line(room, "b@example.org"), line(other, "a@example.org")])
        let m = try GoogleChatImporter.importMbox(at: mbox, into: t.db, me: [GChatFixtures.me]).stats
        #expect(m.inserted == 3 && m.repeatsInFile == 0 && m.heldMatches == 0)
    }

    @Test func aMessageIsOnlyHeldByARowThatHasItsFiles() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let a = GChatFixtures.user("A", "a@example.org")
        _ = try GoogleChatImporter.importMbox(at: try GChatFixtures.smallMbox(t.dir, "m", [
            GChatFixtures.stanza(from: "a@example.org", to: GChatFixtures.me, ms: GChatFixtures.t0, body: "look"),
        ]), into: t.db, me: [GChatFixtures.me])
        // The earlier row has no photo: the copy that has one is written, with its file.
        let folder = try GChatFixtures.smallTakeout(t.dir, "t", [("DM a", [a], [GChatFixtures.message(a, 0, "look", id: "a/1", file: "p.png")])])
        try Data("png".utf8).write(to: folder.appendingPathComponent("Groups/DM a/File-p.png"))
        let s = try GoogleChatImporter.importTakeout(at: folder, into: t.db, root: t.root).stats
        #expect(s.heldMatches == 0 && s.inserted == 1 && s.mediaNewFiles == 1 && mediaFiles(t).count == 1)
        // Now a row has that photo: the same message under another id is held, and no second file appears.
        let again = try GChatFixtures.smallTakeout(t.dir, "u", [("DM a", [a], [GChatFixtures.message(a, 1, "look", file: "p.png")])])
        try Data("png".utf8).write(to: again.appendingPathComponent("Groups/DM a/File-p.png"))
        let r = try GoogleChatImporter.importTakeout(at: again, into: t.db, root: t.root).stats
        #expect(r.heldMatches == 1 && r.inserted == 0 && r.mediaNewFiles == 0 && mediaFiles(t).count == 1)
    }

    @Test func aMessageHeldByItsIDButCarryingANewFileIsCountedAndLedgered() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let a = GChatFixtures.user("A", "a@example.org")
        _ = try GoogleChatImporter.importTakeout(at: try GChatFixtures.smallTakeout(t.dir, "one", [("DM a", [a], [GChatFixtures.message(a, 1, "look", id: "a/1")])]),
                                                 into: t.db, root: t.root)
        let later = try GChatFixtures.smallTakeout(t.dir, "two", [("DM a", [a], [GChatFixtures.message(a, 1, "look", id: "a/1", file: "p.png")])])
        try Data("png".utf8).write(to: later.appendingPathComponent("Groups/DM a/File-p.png"))
        let ledger = t.dir.appendingPathComponent("ledger.tsv")
        let s = try GoogleChatImporter.importTakeout(at: later, into: t.db, root: t.root, ledger: ledger).stats
        #expect(s.heldMatches == 1 && s.heldLacksFiles == 1 && s.inserted == 0 && s.mediaNewFiles == 0)
        #expect(try String(contentsOf: ledger, encoding: .utf8).contains("held-match-lacks-files"))
    }

    @Test func aConversationThatListsNoMembersIsUnreadable() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let a = GChatFixtures.user("A", "a@example.org")
        for (name, info) in [("nokey", "{}"), ("empty", #"{"members": []}"#)] {
            let folder = try GChatFixtures.smallTakeout(t.dir, name, [("DM a", [a], [GChatFixtures.message(a, 1, "x")])])
            try Data(info.utf8).write(to: folder.appendingPathComponent("Groups/DM a/group_info.json"))
            #expect(throws: (any Error).self) { try GoogleChatImporter.importTakeout(at: folder, into: t.db, root: t.root) }
            let seen = try GoogleChatImporter.importTakeout(at: folder, into: t.db, root: t.root, dryRun: true)
            #expect(seen.stats.unreadable == 1 && seen.stats.inserted == 0)
        }
        #expect(try t.db.scalarInt("SELECT count(*) FROM message") == 0)
    }

    @Test func oneEarlierRowHoldsOneMessage() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let a = GChatFixtures.user("A", "a@example.org")
        _ = try GoogleChatImporter.importMbox(at: try GChatFixtures.smallMbox(t.dir, "m", [
            GChatFixtures.stanza(from: "a@example.org", to: GChatFixtures.me, ms: GChatFixtures.t0, body: "ok"),
        ]), into: t.db, me: [GChatFixtures.me])
        let folder = try GChatFixtures.smallTakeout(t.dir, "t", [("DM a", [a], [GChatFixtures.message(a, 0, "ok", id: "a/1"),
                                                                              GChatFixtures.message(a, 1, "ok", id: "a/2")])])
        let s = try GoogleChatImporter.importTakeout(at: folder, into: t.db, root: t.root).stats
        #expect(s.heldMatches == 1 && s.inserted == 1)
        #expect(try t.db.scalarInt("SELECT count(*) FROM message WHERE body = 'ok'") == 2)
    }

    @Test func aMessageIDIsOnlyTheSameMessageInItsOwnConversation() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let a = GChatFixtures.user("A", "a@example.org"), b = GChatFixtures.user("B", "b@example.org")
        let folder = try GChatFixtures.smallTakeout(t.dir, "one", [("DM a", [a], [GChatFixtures.message(a, 1, "hello", id: "x/1")])])
        _ = try GoogleChatImporter.importTakeout(at: folder, into: t.db, root: t.root)
        let other = try GChatFixtures.smallTakeout(t.dir, "two", [("DM b", [b], [GChatFixtures.message(b, 1, "hello", id: "x/1")])])
        let s = try GoogleChatImporter.importTakeout(at: other, into: t.db, root: t.root).stats
        #expect(s.inserted == 1 && s.heldMatches == 0)
    }

    @Test func aDamagedOrMisattributedTakeoutIsNotComplete() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let a = GChatFixtures.user("A", "a@example.org")
        // The owner given right, plus a contact by mistake: their DM has no one but "you" in it.
        let b = GChatFixtures.user("B", "b@example.org")
        let two = try GChatFixtures.smallTakeout(t.dir, "alias", [("DM a", [a], [GChatFixtures.message(a, 1, "from a")]),
                                                                  ("DM b", [b], [GChatFixtures.message(b, 2, "from b")])])
        let wrong = [GChatFixtures.me, "a@example.org"]
        #expect(throws: (any Error).self) { try GoogleChatImporter.importTakeout(at: two, into: t.db, root: t.root, me: wrong) }
        let dry = try GoogleChatImporter.importTakeout(at: two, into: t.db, root: t.root, me: wrong, dryRun: true)
        #expect(dry.stats.incomplete && dry.stats.leftOutNotMine == 1 && dry.stats.inserted == 1)

        // A messages.json with no "messages" in it is unreadable, not an empty conversation.
        let damaged = try GChatFixtures.smallTakeout(t.dir, "nokey", [("DM a", [a], [GChatFixtures.message(a, 1, "x")]), ("DM b", [b], [])])
        try Data(#"{"massages": []}"#.utf8).write(to: damaged.appendingPathComponent("Groups/DM b/messages.json"))
        #expect(throws: (any Error).self) { try GoogleChatImporter.importTakeout(at: damaged, into: t.db, root: t.root) }
        let seen = try GoogleChatImporter.importTakeout(at: damaged, into: t.db, root: t.root, dryRun: true)
        #expect(seen.stats.unreadable == 1 && seen.stats.inserted == 1)
        #expect(try t.db.scalarInt("SELECT count(*) FROM message") == 0)
    }

    @Test func aChatPartThatDoesNotDecodeIsUnreadableNotAnEmail() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let good = GChatFixtures.chatEntry(id: 1, from: "A <a@example.org>", subject: "Chat", [
            GChatFixtures.stanza(from: "a@example.org", to: GChatFixtures.me, ms: GChatFixtures.t0, body: "fine"),
        ])
        let bad = GChatFixtures.chatEntry(id: 2, from: "A <a@example.org>", subject: "Chat", [])
            .replacingOccurrences(of: "Content-Transfer-Encoding: 7bit", with: "Content-Transfer-Encoding: base64")
        let f = t.dir.appendingPathComponent("bad/Chat.mbox")
        try (good + bad).write(to: f.createdParent(), atomically: false, encoding: .utf8)
        let s = try GoogleChatImporter.importMbox(at: f, into: t.db, me: [GChatFixtures.me], dryRun: true).stats
        #expect(s.entries == 2 && s.unreadable == 1 && s.emailsLeftOut == 0 && s.incomplete)
    }

    @Test func aDryRunCopyOnlyReadsTheArchive() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gchat-dry-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        // No archive yet: none appears.
        let absent = ArchiveRoot(url: dir.appendingPathComponent("absent"))
        let empty = try Schema.openScratchCopy(of: absent)
        #expect(try empty.db.scalarInt("SELECT count(*) FROM message") == 0)
        empty.discard()
        #expect(!FileManager.default.fileExists(atPath: absent.url.path))

        let t = try TestArchive(); defer { t.cleanup() }
        _ = try GoogleChatImporter.importMbox(at: try GChatFixtures.smallMbox(t.dir, "m", [
            GChatFixtures.stanza(from: "a@example.org", to: GChatFixtures.me, ms: GChatFixtures.t0, body: "kept"),
        ]), into: t.db, me: [GChatFixtures.me])
        try t.db.exec("PRAGMA wal_checkpoint(TRUNCATE)")
        try t.db.exec("PRAGMA journal_mode = DELETE")
        let copy = try Schema.openScratchCopy(of: t.root)
        defer { copy.discard() }
        #expect(try copy.db.scalarInt("SELECT count(*) FROM message") == 1)
        try copy.db.exec("DELETE FROM message")
        #expect(try t.db.scalarInt("SELECT count(*) FROM message") == 1)
        #expect(try t.db.scalarString("PRAGMA journal_mode") == "delete")
    }

    @Test func aDryRunCopiesAWALArchiveThatHasNoWALFileBesideIt() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        _ = try GoogleChatImporter.importMbox(at: try GChatFixtures.smallMbox(t.dir, "m", [
            GChatFixtures.stanza(from: "a@example.org", to: GChatFixtures.me, ms: GChatFixtures.t0, body: "kept"),
        ]), into: t.db, me: [GChatFixtures.me])
        // The main file alone, as a copy made with SQLite's backup API is left: WAL in its header, no side files.
        try t.db.exec("PRAGMA wal_checkpoint(TRUNCATE)")
        let moved = ArchiveRoot(url: t.dir.appendingPathComponent("moved"))
        try moved.createIfNeeded()
        try FileManager.default.copyItem(at: t.root.databaseURL, to: moved.databaseURL)

        let copy = try Schema.openScratchCopy(of: moved)
        defer { copy.discard() }
        #expect(try copy.db.scalarInt("SELECT count(*) FROM message") == 1)
        for side in ["-wal", "-shm", "-journal"] {
            #expect(!FileManager.default.fileExists(atPath: moved.databaseURL.path + side))
        }
    }

    @Test func aWriterShowsInTheMarksOfADatabase() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        try t.db.exec("PRAGMA wal_checkpoint(TRUNCATE)")
        let moved = t.dir.appendingPathComponent("moved.sqlite")
        try FileManager.default.copyItem(at: t.root.databaseURL, to: moved)
        let still = Schema.writeMarks(moved)
        #expect(Schema.writeMarks(moved) == still && !still.hasWAL)
        try Data().write(to: URL(fileURLWithPath: moved.path + "-wal"))
        #expect(Schema.writeMarks(moved) != still)
        try FileManager.default.removeItem(atPath: moved.path + "-wal")
        let handle = try FileHandle(forWritingTo: moved)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0]))
        try handle.close()
        #expect(Schema.writeMarks(moved) != still)
        // Through a link: the marks are the target's, its -wal included.
        let link = t.dir.appendingPathComponent("link.sqlite")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: moved)
        #expect(Schema.writeMarks(link) == Schema.writeMarks(moved))
        try Data().write(to: URL(fileURLWithPath: moved.path + "-wal"))
        #expect(Schema.writeMarks(link).hasWAL)
    }

    @Test func helpers() {
        #expect(GoogleChatImporter.exportFileName("File-a:b.png", occurrence: 0) == "File-a_b.png")
        #expect(GoogleChatImporter.exportFileName("File-note-1.png", occurrence: 2) == "File-note-1(2).png")
        #expect(GoogleChatImporter.takeoutDate("Saturday, February 3, 2001 at 4:05:06\u{202F}AM UTC") == 981_173_106_000)
        #expect(ServiceKey.of(messageService: "gchat") == .gchat && ServiceKey.gchat.label == "Google Chat")
        #expect(ServiceHandle.gchat(address: " Bob@Example.org ").normalized == "gchat:bob@example.org")
        #expect(HandleKind(rawValue: "gchat-user") == .gchatUser && ServiceKey.allCases.sorted().contains(.gchat))
    }
}
