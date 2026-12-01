import Testing
import Foundation
@testable import ArchiveCore

/// Deleted rows: what can be placed is placed, the rest go into a "Recipient unknown" thread. A phone keeps
/// some deleted messages with no chat and no handle. A row in Recently Deleted keeps its chat in chat_recoverable_message_join (always
/// read); with `placeOrphans` a reply goes into the conversation of the message it replies to (thread_originator_guid: in the
/// snapshot first, then in the archive) and the rest into one "Recipient unknown" thread. Synthetic data only (555-01xx numbers).
@Suite struct ChatDBOrphanTests {
    /// The archive holds the standard snapshot to 2005-05-26, with carol's M-11 stored under the guid X-9 (a message this phone
    /// no longer has). The new snapshot is the standard one plus:
    ///   D-1  alice's line in the group chat, in Recently Deleted (no chat_message_join row; handle alice)
    ///   O-1  my reply to P-1, no chat, no handle; P-1 (a new line to alice, chat 1) comes after it in ROWID order
    ///   O-2  my reply to X-9, no chat, no handle (only the archive knows X-9: carol's thread)
    ///   O-3  my line with no chat, no handle and no reply: nobody to place it with
    ///   O-4  my reply to O-3 (so it goes where O-3 went)
    func scenario() throws -> (t: TestArchive, other: URL, atts: URL) {
        let t = try TestArchive()
        let (url, atts) = try ChatDBFixtures.standard(dir: t.dir)
        try t.importChatDB(url, until: "2005-05-26", attachments: atts)
        try t.db.exec("UPDATE message SET source_key = 'ios:X-9' WHERE source_key = 'ios:M-11'")

        let otherDir = t.dir.appendingPathComponent("other"); try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: true)
        let (other, _) = try ChatDBFixtures.standard(dir: otherDir)
        let ns = IOSFixtures.appleNS, base = ChatDBFixtures.t
        let w = try Database(path: other.path)
        try w.exec("""
            ALTER TABLE message ADD COLUMN thread_originator_guid TEXT;
            CREATE TABLE chat_recoverable_message_join (chat_id INTEGER, message_id INTEGER, delete_date INTEGER, PRIMARY KEY (chat_id, message_id));
            INSERT INTO message(guid, text, handle_id, service, date, is_from_me, thread_originator_guid) VALUES
                ('D-1', 'deleted group line', 1, 'iMessage', \(ns(base + 2000)), 0, NULL),
                ('O-1', 'reply to the new line', 0, 'iMessage', \(ns(base + 2100)), 1, 'P-1'),
                ('O-2', 'reply to a line the phone lost', 0, 'iMessage', \(ns(base + 2200)), 1, 'X-9'),
                ('O-3', 'nobody knows who got this', 0, 'iMessage', \(ns(base + 2300)), 1, NULL),
                ('O-4', 'reply to the unknown line', 0, 'iMessage', \(ns(base + 2400)), 1, 'O-3'),
                ('P-1', 'the new line to alice', 1, 'iMessage', \(ns(base + 2050)), 0, NULL);
            """)
        try w.exec("INSERT INTO chat_recoverable_message_join SELECT 2, ROWID, 1 FROM message WHERE guid = 'D-1'")
        try w.exec("INSERT INTO chat_message_join SELECT 1, ROWID FROM message WHERE guid = 'P-1'")
        return (t, other, atts)
    }

    func thread(_ t: TestArchive, of key: String) throws -> Int64 {
        try t.db.scalarInt("SELECT thread_id FROM message WHERE source_key = '\(key)'")
    }

    @Test func placesWhatCanBePlacedAndTheRestGoToRecipientUnknown() throws {
        let (t, other, atts) = try scenario(); defer { t.cleanup() }
        let threadsBefore = try t.db.scalarInt("SELECT max(id) FROM thread")
        let ledger = t.dir.appendingPathComponent("ledger.tsv")
        let r = try MacChatDBImporter.importChatDB(at: other, into: t.db, root: t.root, until: "2005-06-25", since: "2005-01-26",
                                                   skipKnown: true, attachmentsRoot: atts, addOnly: true, ledger: ledger, placeOrphans: true)
        let s = r.stats
        #expect(s.placeOrphans == true && s.orphansSkipped == 0)
        #expect(s.recoverableChat == 1 && s.placedByReply == 2 && s.placedRecipientUnknown == 2)

        // D-1: the group chat Recently Deleted names, not a 1:1 thread with alice.
        #expect(try thread(t, of: "ios:D-1") == thread(t, of: "ios:M-7"))
        // O-1: alice's thread, by P-1's chat in the snapshot (P-1 comes later in ROWID order).
        #expect(try thread(t, of: "ios:O-1") == thread(t, of: "ios:M-1"))
        #expect(try thread(t, of: "ios:P-1") == thread(t, of: "ios:M-1"))
        // O-2: carol's thread, by the archive's X-9.
        #expect(try thread(t, of: "ios:O-2") == thread(t, of: "ios:X-9"))
        // O-3 and the reply to it (which places nothing, whichever of the two is read first): the one "Recipient unknown" thread, new, untitled before, with no members.
        let unknown = try thread(t, of: "ios:O-3")
        #expect(try thread(t, of: "ios:O-4") == unknown)
        #expect(unknown > threadsBefore)
        #expect(try t.db.scalarString("SELECT key FROM thread WHERE id = \(unknown)") == MacChatDBImporter.recipientUnknownKey)
        #expect(try t.db.scalarString("SELECT title FROM thread WHERE id = \(unknown)") == "Recipient unknown")
        #expect(try t.db.scalarInt("SELECT is_group FROM thread WHERE id = \(unknown)") == 0)
        #expect(try t.db.scalarInt("SELECT count(*) FROM thread_member WHERE thread_id = \(unknown)") == 0)
        #expect(try t.db.scalarInt("SELECT count(*) FROM message WHERE thread_id = \(unknown)") == 2)
        // Sent by me, as the phone says; nothing else was opened as a thread.
        #expect(try t.db.scalarInt("SELECT count(*) FROM message WHERE source_key LIKE 'ios:O-%' AND is_from_me = 1 AND sender_handle_id IS NULL") == 4)
        #expect(try t.db.scalarInt("SELECT count(*) FROM thread WHERE id > \(threadsBefore)") == 1)

        // The ledger names how each was placed.
        let lines = try String(contentsOf: ledger, encoding: .utf8).split(separator: "\n").map(String.init)
        let header = lines[0].split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        let rows = lines.dropFirst().map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
        func decision(_ guid: String) -> String? { rows.first { $0[2] == guid }.map { Dictionary(uniqueKeysWithValues: zip(header, $0))["decision"] ?? "" } }
        #expect(decision("D-1") == "new-recoverable-chat")
        #expect(decision("O-1") == "new-reply-thread" && decision("O-2") == "new-reply-thread")
        #expect(decision("O-3") == "new-recipient-unknown" && decision("O-4") == "new-recipient-unknown")
        #expect(decision("P-1") == "new")
        #expect(rows.count == s.messagesParsed)

        // The same run again is already done; another phone's copy of O-3 is held by its guid and opens nothing new.
        let again = try MacChatDBImporter.importChatDB(at: other, into: t.db, root: t.root, until: "2005-06-25", since: "2005-01-26",
                                                       skipKnown: true, attachmentsRoot: atts, addOnly: true, placeOrphans: true)
        #expect(again.status == .alreadyImported)
        let thirdDir = t.dir.appendingPathComponent("third"); try FileManager.default.createDirectory(at: thirdDir, withIntermediateDirectories: true)
        let third = thirdDir.appendingPathComponent("sms.db")
        try ChatDBFixtures.make(at: third) { db in
            try db.exec("ALTER TABLE message ADD COLUMN thread_originator_guid TEXT")
            try db.exec("INSERT INTO message(guid, text, handle_id, service, date, is_from_me) VALUES ('O-3', 'nobody knows who got this', 0, 'iMessage', \(IOSFixtures.appleNS(ChatDBFixtures.t + 2300)), 1)")
        }
        let s3 = try MacChatDBImporter.importChatDB(at: third, into: t.db, root: t.root, until: "2005-06-25", since: "2005-01-26",
                                                    skipKnown: true, attachmentsRoot: atts, addOnly: true, placeOrphans: true).stats
        #expect(s3.knownElsewhere == 1 && s3.inserted == 0 && s3.placedRecipientUnknown == 0)
        #expect(try t.db.scalarInt("SELECT count(*) FROM message WHERE thread_id = \(unknown)") == 2)
    }

    @Test func withoutTheFlagOrphansAreSkippedButRecentlyDeletedStillHasItsChat() throws {
        let (t, other, atts) = try scenario(); defer { t.cleanup() }
        let ledger = t.dir.appendingPathComponent("ledger.tsv")
        let s = try MacChatDBImporter.importChatDB(at: other, into: t.db, root: t.root, until: "2005-06-25", since: "2005-01-26",
                                                   skipKnown: true, attachmentsRoot: atts, addOnly: true, ledger: ledger).stats
        #expect(s.placeOrphans == nil && s.orphansSkipped == 4 && s.placedByReply == 0 && s.placedRecipientUnknown == 0)
        #expect(s.recoverableChat == 1)
        #expect(try thread(t, of: "ios:D-1") == thread(t, of: "ios:M-7"))
        #expect(try t.db.scalarInt("SELECT count(*) FROM message WHERE source_key LIKE 'ios:O-%'") == 0)
        #expect(try t.db.scalarInt("SELECT count(*) FROM thread WHERE key = '\(MacChatDBImporter.recipientUnknownKey)'") == 0)
        let text = try String(contentsOf: ledger, encoding: .utf8)
        #expect(text.split(separator: "\n").filter { $0.contains("\tO-") && $0.contains("left-out-no-chat-or-handle") }.count == 4)
    }

    /// A snapshot holding only these rows: (guid, text, handle, offset seconds, replies-to), all deleted-looking (no chat join).
    func phone(_ t: TestArchive, _ name: String, _ rows: [(String, String, Int, Int, String?)], chat1: [String] = []) throws -> URL {
        let dir = t.dir.appendingPathComponent(name); try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("sms.db")
        try ChatDBFixtures.make(at: url) { db in
            try db.exec("ALTER TABLE message ADD COLUMN thread_originator_guid TEXT")
            if !chat1.isEmpty {
                try db.exec("INSERT INTO handle(ROWID, id, service) VALUES (1, '+12125550111', 'iMessage')")
                try db.exec("INSERT INTO chat(ROWID, guid, style) VALUES (1, 'c', 45)")
                try db.exec("INSERT INTO chat_handle_join(chat_id, handle_id) VALUES (1, 1)")
            }
            for r in rows {
                try db.exec("INSERT INTO message(guid, text, handle_id, service, date, is_from_me, thread_originator_guid) VALUES "
                    + "('\(r.0)', '\(r.1)', \(r.2), 'iMessage', \(IOSFixtures.appleNS(ChatDBFixtures.t + Int64(r.3))), 1, \(r.4.map { "'\($0)'" } ?? "NULL"))")
            }
            for g in chat1 { try db.exec("INSERT INTO chat_message_join(chat_id, message_id) SELECT 1, ROWID FROM message WHERE guid = '\(g)'") }
        }
        return url
    }

    func orphans(_ t: TestArchive, _ url: URL, _ atts: URL) throws -> ChatDBImportStats {
        try MacChatDBImporter.importChatDB(at: url, into: t.db, root: t.root, until: "2005-06-25", since: "2005-01-26",
                                           skipKnown: true, attachmentsRoot: atts, addOnly: true, placeOrphans: true).stats
    }

    @Test func equalWordsUnderTwoGuidsStayTwoAndALaterPhoneCanPlaceThem() throws {
        let (t, _, atts) = try scenario(); defer { t.cleanup() }
        #expect(try orphans(t, try phone(t, "a", [("U-1", "ok", 0, 3000, nil)]), atts).placedRecipientUnknown == 1)
        // another phone's own "ok" a second later: a different message, not a second copy
        let second = try orphans(t, try phone(t, "b", [("U-2", "ok", 0, 3001, nil)]), atts)
        #expect(second.placedRecipientUnknown == 1 && second.heldMatches == 0)
        let unknown = try thread(t, of: "ios:U-1")
        #expect(try thread(t, of: "ios:U-2") == unknown)

        // a third phone still has U-1's chat: the row moves there, once, and nothing is written twice
        let count = try t.db.scalarInt("SELECT count(*) FROM message")
        let s = try orphans(t, try phone(t, "c", [("U-1", "ok", 0, 3000, nil)], chat1: ["U-1"]), atts)
        #expect(s.movedFromUnknown == 1 && s.inserted == 0)
        #expect(try thread(t, of: "ios:U-1") != unknown)
        #expect(try thread(t, of: "ios:U-1") == thread(t, of: "ios:M-1"))
        #expect(try thread(t, of: "ios:U-2") == unknown)
        #expect(try t.db.scalarInt("SELECT count(*) FROM message") == count)
    }

    @Test func aPlainRunMovesAnUnplacedRowBehindItsCutoffUnlessHeld() throws {
        let (t, _, atts) = try scenario(); defer { t.cleanup() }
        func plain(_ url: URL, until: String, hold: Set<String> = []) throws -> ChatDBImportStats {
            try MacChatDBImporter.importChatDB(at: url, into: t.db, root: t.root, until: until, attachmentsRoot: atts, holdKeys: hold,
                                               placeOrphans: true).stats
        }
        // an ordinary import leaves U-1 unplaced and moves the resume point past it
        _ = try MacChatDBImporter.importChatDB(at: try phone(t, "a", [("U-1", "ok", 0, 3000, nil)]), into: t.db, root: t.root,
                                               until: "2005-06-25", since: "2005-01-26", attachmentsRoot: atts, placeOrphans: true)
        let unknown = try thread(t, of: "ios:U-1")
        let better = try phone(t, "c", [("U-1", "ok", 0, 3000, nil)], chat1: ["U-1"])
        let held = try plain(better, until: "2005-07-26", hold: ["ios:U-1"])
        #expect(held.movedFromUnknown == 0)
        #expect(try thread(t, of: "ios:U-1") == unknown)
        let s = try plain(better, until: "2005-07-26")
        #expect(s.movedFromUnknown == 1 && s.inserted == 0)
        #expect(try thread(t, of: "ios:U-1") == thread(t, of: "ios:M-1"))
    }

    @Test func aChainOfRepliesIsFollowedWhateverTheRowOrder() throws {
        let (t, _, atts) = try scenario(); defer { t.cleanup() }
        // C-2 replies to C-1, which replies to C-0 (in chat 1); the two orphans are stored deepest first.
        let url = try phone(t, "chain", [("C-2", "third", 0, 3200, "C-1"), ("C-1", "second", 0, 3100, "C-0"), ("C-0", "first", 1, 3000, nil)],
                            chat1: ["C-0"])
        let s = try orphans(t, url, atts)
        #expect(s.placedByReply == 2 && s.placedRecipientUnknown == 0)
        #expect(try thread(t, of: "ios:C-2") == thread(t, of: "ios:C-0"))
        #expect(try thread(t, of: "ios:C-1") == thread(t, of: "ios:C-0"))
    }

    @Test func statsFromAnOlderBuildStillDecode() throws {
        let s = try JSONDecoder().decode(ChatDBImportStats.self, from: Data(#"{"snapshotSHA256":"x","inserted":3}"#.utf8))
        #expect(s.inserted == 3 && s.recoverableChat == 0 && s.placeOrphans == nil && s.placedByReply == 0 && s.placedRecipientUnknown == 0)
    }
}
