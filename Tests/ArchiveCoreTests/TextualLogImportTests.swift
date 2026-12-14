import Testing
import Foundation
@testable import ArchiveCore

/// A synthetic Textual historic log (invented networks, nicks and text), its lines archived under Textual's class name.
@objc(MATestTextualLine) final class TLine: NSObject, NSCoding {
    let command: String, lineType: Int, memberType: Int, nick: String?, body: String, at: Date
    init(_ command: String, _ lineType: Int, me: Bool = false, _ nick: String?, _ body: String, _ secs: Double) {
        self.command = command; self.lineType = lineType; memberType = me ? 1 : 0; self.nick = nick; self.body = body
        at = Date(timeIntervalSince1970: secs)
    }
    func encode(with c: NSCoder) {
        c.encode(command, forKey: "command"); c.encode(lineType, forKey: "lineType"); c.encode(memberType, forKey: "memberType")
        if let nick { c.encode(nick, forKey: "nickname") }
        c.encode(body, forKey: "messageBody"); c.encode(at as NSDate, forKey: "receivedAt"); c.encode(false, forKey: "isEncrypted")
        c.encode(["x"] as NSArray, forKey: "highlightKeywords")
    }
    required init?(coder: NSCoder) { nil }
}

enum TextualFixtures {
    /// A made-up key, assembled here so secret scanners do not take the test text for a real one.
    static let fakeKey = "pass" + "key=" + String(repeating: "0a", count: 8)
    static let t0: Double = 1_100_000_000
    static let lobby = "AAAA-LOBBY", dev = "BBBB-DEV", console = "CCCC-CONSOLE", query = "DDDD-QUERY", other = "EEEE-OTHERNET"

    static func blob(_ l: TLine) throws -> Data {
        let a = NSKeyedArchiver(requiringSecureCoding: false)
        a.setClassName("TVCLogLine", for: TLine.self)
        a.encode(l, forKey: NSKeyedArchiveRootObjectKey)
        a.finishEncoding()
        return a.encodedData
    }

    /// The store: `lines` go in the main file; `walLines` only into its -wal, which is copied beside a copy of the main file
    /// while the writer still holds it open (so it is not checkpointed).
    static func store(at url: URL, _ lines: [(String, TLine)], walLines: [(String, TLine)] = []) throws {
        let work = url.deletingLastPathComponent().appendingPathComponent("work-" + UUID().uuidString + ".sqlite")
        let db = try Database(path: work.path)
        try db.exec("CREATE TABLE ZLOGLINE2 (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER, ZENTRYIDENTIFIER INTEGER, ZSESSIONIDENTIFIER INTEGER, ZENTRYCREATIONDATE FLOAT, ZLOGLINEUNIQUEIDENTIFIER VARCHAR, ZLOGLINEVIEWIDENTIFIER VARCHAR, ZLOGLINEDATA BLOB)")
        var n = 0
        func put(_ rows: [(String, TLine)]) throws {
            for (view, l) in rows {
                n += 1
                let st = try db.prepare("INSERT INTO ZLOGLINE2(ZENTRYCREATIONDATE, ZLOGLINEUNIQUEIDENTIFIER, ZLOGLINEVIEWIDENTIFIER, ZLOGLINEDATA) VALUES (?,?,?,?)")
                st.bind(1, l.at.timeIntervalSince1970).bind(2, "U-\(n)").bind(3, view).bindBlob(4, try blob(l))
                try st.run()
            }
        }
        try put(lines)
        try db.exec("PRAGMA journal_mode = WAL"); try db.exec("PRAGMA wal_autocheckpoint = 0")
        try put(walLines)
        try FileManager.default.copyItem(at: work, to: url)
        let wal = URL(fileURLWithPath: work.path + "-wal")
        if !walLines.isEmpty { try FileManager.default.copyItem(at: wal, to: URL(fileURLWithPath: url.path + "-wal")) }
        _ = db
    }

    static func settings(at url: URL) throws {
        let p: [String: Any] = ["World Controller Client Configurations": [
            ["connectionName": "Example Net", "serverAddress": "irc.example.net", "nickname": "owner", "uniqueIdentifier": console,
             "channelList": [["channelName": "#lobby", "uniqueIdentifier": lobby], ["channelName": "#dev", "uniqueIdentifier": dev]]],
            ["connectionName": "OtherNet", "serverAddress": "irc.example.org", "nickname": "owner", "uniqueIdentifier": "FFFF",
             "channelList": [["channelName": "#lobby", "uniqueIdentifier": other]]],
        ]]
        try PropertyListSerialization.data(fromPropertyList: p, format: .binary, options: 0).write(to: url)
    }

    static func setup() throws -> (TestArchive, URL, URL) {
        let t = try TestArchive()
        let store = t.dir.appendingPathComponent("logControllerHistoricLog_X.sqlite"), plist = t.dir.appendingPathComponent("textual.plist")
        try settings(at: plist)
        try TextualFixtures.store(at: store, [
            (console, TLine("372", 7, nil, "- welcome to the server -", t0)),
            (console, TLine("notice", 14, "NickServ", "This nickname is registered.", t0 + 1)),
            (lobby, TLine("join", 9, nil, "alice joined the channel", t0 + 2)),
            (lobby, TLine("privmsg", 17, "Alice", "hello \u{02}there\u{0F}, \u{03}4,1red\u{03} text", t0 + 3)),
            (lobby, TLine("privmsg", 17, me: true, "owner", "hi alice", t0 + 4)),
            (lobby, TLine("privmsg", 1, "bob", "waves", t0 + 5)),
            (lobby, TLine("privmsg", 17, "bob", "lol", t0 + 6)),
            (lobby, TLine("privmsg", 17, "bob", "lol", t0 + 6)),                       // said twice: two lines, two messages
            (lobby, TLine("privmsg", 17, me: true, "owner", "identify hunter2", t0 + 7)),
            (lobby, TLine("privmsg", 17, "carol", "grab it from https://tracker.example/announce.php?" + fakeKey, t0 + 8)),
            (lobby, TLine("privmsg", 17, "carol", "   ", t0 + 9)),
            (lobby, TLine("notice", 14, "botty", "new upload", t0 + 10)),
            (lobby, TLine("privmsg", 17, "dave", "held by the list", t0 + 11)),
            (query, TLine("msg", 17, me: true, "owner", "enter #lobby owner secretkey", t0 + 12)),
            (query, TLine("privmsg", 17, "TrackerBot", "welcome in", t0 + 13)),
            (other, TLine("privmsg", 17, "alice", "same nick, other network", t0 + 14)),
        ], walLines: [
            (dev, TLine("privmsg", 17, "erin", "commit 3f2a1b9c8d7e6f5a4b3c2d1e0f9a8b7c6d5e4f3a looks right", t0 + 20)),
        ])
        return (t, store, plist)
    }
}

@Suite struct TextualLogImportTests {
    @Test func importsChannelMessagesOnly() throws {
        let (t, store, plist) = try TextualFixtures.setup(); defer { t.cleanup() }
        let ledger = t.dir.appendingPathComponent("ledger.tsv")
        let r = try TextualLogImporter.importLog(at: store, settings: [plist], ownNicks: ["owner"], into: t.db, origin: "host:/x/log.sqlite",
                                                 holdKeys: ["textual:\(TextualFixtures.lobby):U-13"], ledger: ledger)
        let s = r.stats
        #expect(r.status == .imported)
        #expect(s.lines == 17 && s.unreadable == 0)
        // Alice, owner, bob's action, bob's two lols, alice on the other network, erin (from the -wal).
        #expect(s.inserted == 7 && s.fromMe == 1 && s.actions == 1)
        #expect(s.leftOutNotChannel == 4 && s.leftOutNotMessage == 2 && s.leftOutEmpty == 1 && s.heldByList == 1)
        #expect(s.leftOutCredential == ["nickserv-identify": 1, "announce-url": 1])
        #expect(s.ownNickNotMarked == 0 && s.channels == 3 && s.threads == 3 && s.people == 4)
        #expect(try t.db.scalarString("SELECT body FROM message WHERE source_key = 'textual:\(TextualFixtures.lobby):U-4'") == "hello there, red text")
        #expect(try t.db.scalarString("SELECT body FROM message WHERE source_key = 'textual:\(TextualFixtures.lobby):U-6'") == "* waves")
        #expect(try t.db.scalarInt("SELECT count(*) FROM message WHERE body = 'lol'") == 2)
        #expect(try t.db.scalarInt("SELECT ts_ms FROM message WHERE source_key = 'textual:\(TextualFixtures.lobby):U-4'") == Int64(TextualFixtures.t0 + 3) * 1000)
        // Mine: no sender; theirs: a per-network nick handle.
        #expect(try t.db.scalarString("SELECT is_from_me || '|' || coalesce(sender_handle_id, '-') FROM message WHERE body = 'hi alice'") == "1|-")
        #expect(try t.db.scalarString("SELECT h.normalized || '|' || h.raw || '|' || h.kind FROM message m JOIN handle h ON h.id = m.sender_handle_id WHERE m.source_key = 'textual:\(TextualFixtures.lobby):U-4'")
                == "irc:examplenet:alice|Alice|irc-user")
        #expect(try t.db.scalarString("SELECT h.normalized FROM message m JOIN handle h ON h.id = m.sender_handle_id WHERE m.body = 'same nick, other network'") == "irc:othernet:alice")
        // One group thread per network + channel, named for the channel and its network.
        #expect(try t.db.scalarString("SELECT key || '|' || is_group || '|' || service || '|' || origin || '|' || title || '|' || external_id FROM thread WHERE external_id = 'textual:\(TextualFixtures.lobby)'")
                == "irc:examplenet/#lobby|1|irc|group|#lobby (Example Net)|textual:\(TextualFixtures.lobby)")
        #expect(try t.db.scalarInt("SELECT count(*) FROM thread WHERE service = 'irc'") == 3)
        #expect(try t.db.scalarInt("SELECT count(*) FROM thread_member tm JOIN thread t ON t.id = tm.thread_id WHERE t.external_id = 'textual:\(TextualFixtures.lobby)'") == 2)
        // Nothing from a console or a query, and no credential text anywhere.
        #expect(try t.db.scalarInt("SELECT count(*) FROM message WHERE body LIKE '%hunter2%' OR body LIKE '%passkey%' OR body LIKE '%secretkey%' OR body LIKE '%welcome%'") == 0)
        // The ledger: one line per store row, never the text; the written ids are the database's.
        let body = try String(contentsOf: ledger, encoding: .utf8)
        #expect(!body.contains("hunter2") && !body.contains("passkey=") && !body.contains("hello"))
        let lines = body.split(separator: "\n").dropFirst().map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
        #expect(lines.count == 17)
        #expect(lines.contains { $0[3] == "U-9" && $0[7] == "left-out-credential:nickserv-identify" })
        #expect(lines.contains { $0[0] == TextualFixtures.query && $0[7] == "left-out-not-a-channel" })
        let written = Set(lines.compactMap { $0[7] == "new" ? Int64($0[8]) : nil })
        var inDB = Set<Int64>()
        let st = try t.db.prepare("SELECT id FROM message WHERE source_id = \(r.sourceID)")
        while try st.step() { inDB.insert(st.int(0)) }
        #expect(written == inDB && written.count == 7)
        // Again: nothing.
        #expect(try TextualLogImporter.importLog(at: store, settings: [plist], into: t.db, holdKeys: ["textual:\(TextualFixtures.lobby):U-13"]).status == .alreadyImported)
    }

    @Test func aDryRunWritesNothingButTheLedger() throws {
        let (t, store, plist) = try TextualFixtures.setup(); defer { t.cleanup() }
        let before = try t.db.scalarInt("SELECT (SELECT count(*) FROM message) + (SELECT count(*) FROM thread) + (SELECT count(*) FROM source) + (SELECT count(*) FROM handle)")
        let ledger = t.dir.appendingPathComponent("dry.tsv")
        let r = try TextualLogImporter.importLog(at: store, settings: [plist], into: t.db, dryRun: true, ledger: ledger)
        #expect(r.status == .dryRun && r.stats.inserted == 8)
        #expect(try t.db.scalarInt("SELECT (SELECT count(*) FROM message) + (SELECT count(*) FROM thread) + (SELECT count(*) FROM source) + (SELECT count(*) FROM handle)") == before)
        #expect(try String(contentsOf: ledger, encoding: .utf8).split(separator: "\n").count == 18)
        // A real run after it still imports.
        #expect(try TextualLogImporter.importLog(at: store, settings: [plist], into: t.db).stats.inserted == 8)
    }

    @Test func credentialsAreRecognizedWithoutCatchingOrdinaryChat() {
        let caught = ["identify hunter2", "/msg NickServ IDENTIFY owner hunter2", "ns identify hunter2", "/ns ghost owner hunter2",
                      "ENTER owner key123 #lobby", "enter #a,#b owner key123", "my " + "passkey: " + String(repeating: "x", count: 12),
                      "https://t.example/announce?passkey=abcdef", "0123456789abcdef0123456789abcdef", "password: hunter2"]
        for c in caught { #expect(TextualLogImporter.credentialReason(c) != nil, "\(c)") }
        let fine = ["I can't identify this song at all", "id like that", "enter the room", "the password was wrong again",
                    "commit 3f2a1b9c8d7e6f5a4b3c2d1e0f9a8b7c6d5e4f3a", "look https://img.example.com/0123456789abcdef0123456789abcdef.jpg", "check #lobby-announce", "pass the salt"]
        for f in fine { #expect(TextualLogImporter.credentialReason(f) == nil, "\(f)") }
    }

    @Test func formattingIsStripped() {
        #expect(TextualLogImporter.stripFormatting("\u{02}b\u{02} \u{1D}i\u{1D} \u{1F}u\u{1F} \u{03}12,04c\u{03} \u{03}5x\u{0F}") == "b i u c x")
        #expect(TextualLogImporter.stripFormatting("\u{03},5 keeps the comma") == ",5 keeps the comma")
    }

    @Test func settingsNameOnlyChannels() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let plist = t.dir.appendingPathComponent("s.plist")
        try TextualFixtures.settings(at: plist)
        let ch = try TextualLogImporter.channels(fromSettings: [plist])
        #expect(ch.count == 3 && ch[TextualFixtures.lobby] == .init(network: "Example Net", name: "#lobby") && ch[TextualFixtures.console] == nil)
        #expect(ServiceKey.of(messageService: "irc") == .irc && ServiceKey.irc.label == "IRC")
        #expect(ServiceHandle.irc(network: "Example Net", nick: "Alice").normalized == "irc:examplenet:alice")
    }
}
