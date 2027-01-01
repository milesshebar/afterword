import Testing
import Foundation
@testable import ArchiveCore

/// `--place-orphans`, the last resort: a deleted message that names no chat, no recipient and no placeable message it replies to goes by
/// who answered it (an inline reply the archive holds, else a tapback). Synthetic data only (555-01xx numbers).
@Suite struct ChatDBAnswerTests {
    /// One row of a phone that lost its chats: no chat_message_join unless `chat` names one.
    struct Row {
        var guid: String, text: String?, handle = 0, at: Int64, me = true, repliesTo: String? = nil, tapbackOn: String? = nil, type = 2000, chat: Int? = nil
    }
    static let base = ChatDBFixtures.t + 10_000

    /// The archive holds the standard snapshot: M-1 alice's one-to-one chat, M-7 the group with alice and bob, M-11 carol's.
    func archive() throws -> (t: TestArchive, atts: URL) {
        let t = try TestArchive()
        let (url, atts) = try ChatDBFixtures.standard(dir: t.dir)
        try t.importChatDB(url, until: "2005-05-26", attachments: atts)
        return (t, atts)
    }

    /// Handles and chats as in the standard snapshot (1 alice, 2 bob, 3 carol; chat 1 alice, 2 the group, 3 carol).
    func phone(_ t: TestArchive, _ name: String, _ rows: [Row]) throws -> URL {
        let dir = t.dir.appendingPathComponent(name); try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("sms.db")
        func q(_ s: String?) -> String { s.map { "'\($0)'" } ?? "NULL" }
        try ChatDBFixtures.make(at: url) { db in
            try db.exec("""
                ALTER TABLE message ADD COLUMN thread_originator_guid TEXT;
                INSERT INTO handle(id, service) VALUES ('+12125550111','iMessage'), ('bob@example.com','iMessage'), ('+12125550133','SMS');
                INSERT INTO chat(guid, style) VALUES ('c1', 45), ('c2', 43), ('c3', 45);
                INSERT INTO chat_handle_join VALUES (1,1), (2,1), (2,2), (3,3);
                """)
            for r in rows {
                try db.exec("INSERT INTO message(guid, text, handle_id, service, date, is_from_me, thread_originator_guid, associated_message_type, associated_message_guid) VALUES "
                    + "('\(r.guid)', \(q(r.text)), \(r.handle), 'iMessage', \(IOSFixtures.appleNS(Self.base + r.at)), \(r.me ? 1 : 0), \(q(r.repliesTo)), "
                    + "\(r.tapbackOn == nil ? 0 : r.type), \(q(r.tapbackOn.map { "p:0/" + $0 })))")
                if let c = r.chat { try db.exec("INSERT INTO chat_message_join(chat_id, message_id) SELECT \(c), ROWID FROM message WHERE guid = '\(r.guid)'") }
            }
        }
        return url
    }

    @discardableResult
    func place(_ t: TestArchive, _ url: URL, _ atts: URL, since: String = "2005-01-26", ledger: URL? = nil) throws -> ChatDBImportStats {
        try MacChatDBImporter.importChatDB(at: url, into: t.db, root: t.root, until: "2005-06-25", since: since, skipKnown: true,
                                           attachmentsRoot: atts, addOnly: true, ledger: ledger, placeOrphans: true).stats
    }
    func thread(_ t: TestArchive, _ guid: String) throws -> Int64 { try t.db.scalarInt("SELECT thread_id FROM message WHERE source_key = 'ios:\(guid)'") }
    func note(_ t: TestArchive, _ guid: String) throws -> String? { try t.db.scalarString("SELECT note FROM message WHERE source_key = 'ios:\(guid)'") }
    func unknown(_ t: TestArchive) throws -> Int64 { try t.db.scalarInt("SELECT coalesce(max(id), -1) FROM thread WHERE key = '\(MacChatDBImporter.recipientUnknownKey)'") }

    @Test func aReplyThenATapbackPlaceAMessageAndTheDataSaysItIsInferred() throws {
        let (t, atts) = try archive(); defer { t.cleanup() }
        let before = try t.db.scalarInt("SELECT max(id) FROM thread")
        // The answers come after the messages they answer, and the replies' rows are new in this very import.
        let url = try phone(t, "a", [
            Row(guid: "R-1", text: "who wants the sofa", at: 0),
            Row(guid: "R-2", text: "me", handle: 2, at: 60, me: false, repliesTo: "R-1", chat: 2),
            Row(guid: "T-1", text: "landed", at: 100),
            Row(guid: "T-2", text: nil, handle: 3, at: 130, me: false, tapbackOn: "T-1"),
            Row(guid: "N-1", text: "no one answered this", at: 200),
            Row(guid: "L-1", text: "still have it", at: 300, repliesTo: "R-1")])
        let ledger = t.dir.appendingPathComponent("ledger.tsv")
        let s = try place(t, url, atts, ledger: ledger)
        #expect(s.messagesParsed == 6 && s.inserted == 5)
        #expect(s.answeredByReply == 1 && s.answeredByTapback == 1 && s.answeredLinked == 1 && s.placedRecipientUnknown == 1 && s.placedByReply == 0)
        // R-1 by bob's reply in the group, T-1 by carol's tapback, L-1 with the message it replies to, N-1 nowhere.
        #expect(try thread(t, "R-1") == thread(t, "M-7") && thread(t, "L-1") == thread(t, "M-7"))
        #expect(try thread(t, "T-1") == thread(t, "M-11"))
        #expect(try thread(t, "N-1") == unknown(t))
        #expect(try t.db.scalarInt("SELECT count(*) FROM thread WHERE id > \(before)") == 1)       // only "Recipient unknown"
        // Visible in the rows, in the stored list and in the run's own ledger.
        #expect(try note(t, "R-1") == "placed by who answered (a reply)")
        #expect(try note(t, "T-1") == "placed by who answered (a tapback)")
        #expect(try note(t, "L-1") == "placed by who answered (a linked message)")
        #expect(try note(t, "N-1") == nil && note(t, "R-2") == nil)
        let source = try t.db.scalarInt("SELECT max(id) FROM source")
        let list = try #require(try ImportLedger.load(t.db, sourceID: source)).split(separator: "\n").map { $0.split(separator: "\t").map(String.init) }
        #expect(list.count == 4)
        for (guid, by, evidence) in [("R-1", "reply", "R-2"), ("T-1", "tapback", "T-2"), ("L-1", "linked", "R-1")] {
            let id = try t.db.scalarInt("SELECT id FROM message WHERE source_key = 'ios:\(guid)'")
            #expect(list.contains(["\(id)", guid, "\(try thread(t, guid))", by, evidence]))
        }
        let lines = try String(contentsOf: ledger, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 1 + s.messagesParsed)
        for (guid, d) in [("R-1", "new-answered-by-reply"), ("T-1", "new-answered-by-tapback"), ("L-1", "new-answered-linked"), ("N-1", "new-recipient-unknown")] {
            #expect(lines.contains { $0.contains("\t\(guid)\t") && $0.contains("\t\(d)\t") })
        }
        // The same phone read again with another start day: nothing is added, moved or noted.
        let rows = try t.db.scalarInt("SELECT count(*) FROM message")
        let again = try place(t, url, atts, since: "2005-01-27")
        #expect(again.inserted == 0 && again.movedFromUnknown == 0 && again.answeredByReply + again.answeredByTapback + again.answeredLinked == 0)
        #expect(try t.db.scalarInt("SELECT count(*) FROM message") == rows)
        #expect(try thread(t, "N-1") == unknown(t))
    }

    @Test func evidenceThatDisagreesPlacesNothing() throws {
        let (t, atts) = try archive(); defer { t.cleanup() }
        let url = try phone(t, "a", [
            // replies in two conversations
            Row(guid: "A-1", text: "a", at: 0), Row(guid: "A-2", text: "x", handle: 1, at: 1, me: false, repliesTo: "A-1", chat: 1),
            Row(guid: "A-3", text: "y", handle: 3, at: 2, me: false, repliesTo: "A-1", chat: 3),
            // two people's tapbacks
            Row(guid: "B-1", text: "b", at: 100), Row(guid: "B-2", text: nil, handle: 1, at: 101, me: false, tapbackOn: "B-1"),
            Row(guid: "B-3", text: nil, handle: 3, at: 102, me: false, tapbackOn: "B-1"),
            // carol reacted to a message alice replied to one-to-one
            Row(guid: "C-1", text: "c", at: 200), Row(guid: "C-2", text: "z", handle: 1, at: 201, me: false, repliesTo: "C-1", chat: 1),
            Row(guid: "C-3", text: nil, handle: 3, at: 202, me: false, tapbackOn: "C-1"),
            // the phone files the tapback under the group
            Row(guid: "D-1", text: "d", at: 300), Row(guid: "D-2", text: nil, handle: 1, at: 301, me: false, tapbackOn: "D-1", chat: 2),
            // bob has no one-to-one conversation in the archive, and none is opened for him
            Row(guid: "E-1", text: "e", at: 400), Row(guid: "E-2", text: nil, handle: 2, at: 401, me: false, tapbackOn: "E-1"),
            // my own tapback says nothing about who got it
            Row(guid: "F-1", text: "f", at: 500), Row(guid: "F-2", text: nil, at: 501, tapbackOn: "F-1"),
            // two linked orphans, answered from two conversations
            Row(guid: "G-1", text: "g", at: 600), Row(guid: "G-2", text: "h", at: 601, repliesTo: "G-1"),
            Row(guid: "G-3", text: nil, handle: 3, at: 602, me: false, tapbackOn: "G-2"), Row(guid: "G-4", text: "w", handle: 1, at: 603, me: false, repliesTo: "G-1", chat: 1)])
        let threads = try t.db.scalarInt("SELECT count(*) FROM thread")
        let s = try place(t, url, atts)
        #expect(s.answeredByReply + s.answeredByTapback + s.answeredLinked == 0 && s.placedRecipientUnknown == 8)
        for g in ["A-1", "B-1", "C-1", "D-1", "E-1", "F-1", "G-1", "G-2"] { #expect(try thread(t, g) == unknown(t) && note(t, g) == nil) }
        #expect(try t.db.scalarInt("SELECT count(*) FROM thread") == threads + 1)
        #expect(try ImportLedger.load(t.db, sourceID: t.db.scalarInt("SELECT max(id) FROM source")) == nil)
    }

    @Test func aTapbackAgreesWithAReplyInAGroupItsAuthorIsIn() throws {
        let (t, atts) = try archive(); defer { t.cleanup() }
        let s = try place(t, try phone(t, "a", [
            Row(guid: "A-1", text: "a", at: 0), Row(guid: "A-2", text: "x", handle: 2, at: 1, me: false, repliesTo: "A-1", chat: 2),
            Row(guid: "A-3", text: nil, handle: 1, at: 2, me: false, tapbackOn: "A-1")]), atts)
        #expect(s.answeredByReply == 1)
        #expect(try thread(t, "A-1") == thread(t, "M-7"))       // not alice's own chat
    }

    @Test func whatIsCertainStillComesFirst() throws {
        let (t, atts) = try archive(); defer { t.cleanup() }
        // my line answers carol's M-11; alice's tapback does not outweigh that
        let s = try place(t, try phone(t, "a", [Row(guid: "A-1", text: "a", at: 0, repliesTo: "M-11"),
                                                Row(guid: "A-2", text: nil, handle: 1, at: 1, me: false, tapbackOn: "A-1")]), atts)
        #expect(s.placedByReply == 1 && s.answeredByTapback == 0)
        #expect(try thread(t, "A-1") == thread(t, "M-11") && note(t, "A-1") == nil)
    }

    @Test func aRowAlreadyInRecipientUnknownIsNotMovedByInference() throws {
        let (t, atts) = try archive(); defer { t.cleanup() }
        try place(t, try phone(t, "a", [Row(guid: "U-1", text: "u", at: 0), Row(guid: "U-2", text: "v", at: 5, repliesTo: "Z-1")]), atts)
        #expect(try thread(t, "U-1") == unknown(t) && thread(t, "U-2") == unknown(t))
        // a later phone holds a tapback on U-1, and Z-1 with one: Z-1 is placed by it, U-1 and the reply to Z-1 stay
        let later = try phone(t, "b", [Row(guid: "U-1", text: "u", at: 0), Row(guid: "U-2", text: "v", at: 5, repliesTo: "Z-1"), Row(guid: "Z-1", text: "z", at: 2),
                                       Row(guid: "U-9", text: nil, handle: 1, at: 9, me: false, tapbackOn: "U-1"),
                                       Row(guid: "Z-9", text: nil, handle: 1, at: 9, me: false, tapbackOn: "Z-1")])
        let s = try place(t, later, atts)
        #expect(s.answeredByTapback == 1 && s.movedFromUnknown == 0)
        #expect(try place(t, later, atts, since: "2005-01-27").movedFromUnknown == 0)
        #expect(try thread(t, "Z-1") == thread(t, "M-1") && thread(t, "U-1") == unknown(t) && thread(t, "U-2") == unknown(t))
        // another phone's new reply to Z-1 goes with it, and says it rests on an inference
        let s3 = try place(t, try phone(t, "c", [Row(guid: "V-1", text: "w", at: 20, repliesTo: "Z-1")]), atts)
        #expect(s3.answeredLinked == 1 && s3.placedByReply == 0)
        #expect(try thread(t, "V-1") == thread(t, "M-1") && note(t, "V-1") == "placed by who answered (a linked message)")
        // a snapshot that names the chat still moves a row out
        #expect(try place(t, try phone(t, "d", [Row(guid: "U-1", text: "u", at: 0, chat: 3)]), atts).movedFromUnknown == 1)
        #expect(try thread(t, "U-1") == thread(t, "M-11"))
    }

    @Test func anOrphanMissingItsFileKeepsThatNoteAndIsStillListed() throws {
        let (t, atts) = try archive(); defer { t.cleanup() }
        let url = try phone(t, "a", [Row(guid: "A-1", text: "look", at: 0), Row(guid: "A-2", text: nil, handle: 1, at: 1, me: false, tapbackOn: "A-1")])
        try Database(path: url.path).exec("""
            INSERT INTO attachment(guid, filename, transfer_name) VALUES ('F1', '~/Library/Messages/Attachments/zz/1/F1/gone.jpg', 'gone.jpg');
            INSERT INTO message_attachment_join SELECT ROWID, 1 FROM message WHERE guid = 'A-1';
            """)
        #expect(try place(t, url, atts).answeredByTapback == 1)
        #expect(try note(t, "A-1") == "(attachment not on this Mac, offloaded to iCloud: gone.jpg)")
        #expect(try OrphanAnswers.placedEarlier(t.db) == ["A-1"])
    }

    @Test func olderStatsStillDecode() throws {
        let s = try JSONDecoder().decode(ChatDBImportStats.self, from: Data(#"{"snapshotSHA256":"x","placedByReply":3}"#.utf8))
        #expect(s.placedByReply == 3 && s.answeredByReply == 0 && s.answeredByTapback == 0 && s.answeredLinked == 0)
    }
}
