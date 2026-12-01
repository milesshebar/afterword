import Testing
import Foundation
@testable import ArchiveCore

/// Stale "offloaded to iCloud" notes: names leave a note only when the shown row has the file. Synthetic data.
@Suite struct OffloadedNotesCleanTests {
    /// The standard snapshot: M-3 carries IMG_0001.HEIC (a photo-only message). M-3's chat.db row is made a provenance duplicate of a canonical row from another
    /// source (as the iPhone rows are), and the attachment moves to that canonical row; the duplicate gets a stale two-name note and
    /// is an attachment-only system line. M-4 (canonical) keeps its real note "IMG_0002.HEIC, video.mov" (not held: must stay).
    static func archive() throws -> (TestArchive, photoSha: String, dup: Int64, canon: Int64, m4: Int64) {
        let t = try TestArchive()
        let (url, atts) = try ChatDBFixtures.standard(dir: t.dir)
        try t.importChatDB(url, until: "2005-05-26", attachments: atts)
        let photoSha = try t.db.scalarString("SELECT sha256 FROM attachment LIMIT 1")!
        try t.db.exec("INSERT INTO source(kind, path, sha256, bytes, imported_at) VALUES ('ios-backup', 'x', 'phone', 0, 0)")
        let dup = try t.db.scalarInt("SELECT id FROM message WHERE source_key = 'ios:M-3'")
        try t.db.exec("""
            INSERT INTO message(thread_id, sender_handle_id, ts_ms, is_from_me, service, body, source_id, source_key, canonical_id, content_hash)
            SELECT thread_id, sender_handle_id, ts_ms, is_from_me, service, body, (SELECT max(id) FROM source), 'ios:M-3', NULL, content_hash
            FROM message WHERE id = \(dup)
            """)
        let canon = try t.db.scalarInt("SELECT max(id) FROM message")
        try t.db.exec("UPDATE message SET canonical_id = \(canon), kind = 'system', body = NULL, note = '(2 attachments not on this Mac, offloaded to iCloud: IMG_0001.HEIC, other.jpg)' WHERE id = \(dup)")
        try t.db.exec("UPDATE attachment SET message_id = \(canon) WHERE message_id = \(dup)")
        let m4 = try t.db.scalarInt("SELECT id FROM message WHERE source_key = 'ios:M-4'")
        return (t, photoSha, dup, canon, m4)
    }

    static func list(_ dir: URL, _ rows: [(Int64, String, String)]) throws -> URL {
        let u = dir.appendingPathComponent("notes-\(UUID().uuidString).tsv")
        let body = (["message_id\tname\tsha256\tevidence"] + rows.map { "\($0.0)\t\(AttachmentPlan.escape($0.1))\t\($0.2)\ttest" }).joined(separator: "\n") + "\n"
        try body.write(to: u, atomically: false, encoding: .utf8)
        return u
    }

    @Test func dryRunWritesNothingAndApplyCleansOnlyHeldNames() throws {
        let (t, photo, dup, _, m4) = try Self.archive(); defer { t.cleanup() }
        let other = String(repeating: "a", count: 64)
        let l = try Self.list(t.dir, [(dup, "IMG_0001.HEIC", photo), (dup, "other.jpg", other), (m4, "IMG_0002.HEIC", photo), (9_999_999, "x.jpg", photo)])
        let before = try t.db.scalarString("SELECT note FROM message WHERE id = \(dup)")
        let dry = try OffloadedNotesClean.run(list: l, into: t.db, apply: false)
        #expect(dry.status == .dryRun && dry.stats.shortened == 1 && dry.stats.notOnShownRow == 2 && dry.stats.messageMissing == 1)
        #expect(try t.db.scalarString("SELECT note FROM message WHERE id = \(dup)") == before)
        #expect(try t.db.scalarInt("SELECT count(*) FROM source WHERE kind = 'offloaded-notes-clean'") == 0)

        let r = try OffloadedNotesClean.run(list: l, into: t.db, apply: true)
        #expect(r.status == .applied && r.stats.shortened == 1 && r.stats.cleared == 0 && r.stats.messagesChanged == 1)
        // other.jpg is not on the shown row: it stays listed; M-4's real note is untouched (its row lacks the file).
        #expect(try t.db.scalarString("SELECT note FROM message WHERE id = \(dup)") == "(attachment not on this Mac, offloaded to iCloud: other.jpg)")
        #expect(try t.db.scalarString("SELECT kind FROM message WHERE id = \(dup)") == "system")
        #expect(try t.db.scalarString("SELECT note FROM message WHERE id = \(m4)") == "(2 attachments not on this Mac, offloaded to iCloud: IMG_0002.HEIC, video.mov)")
        #expect(r.ledger.split(separator: "\n").count == 5)
        #expect(try ImportLedger.load(t.db, sourceID: t.db.scalarInt("SELECT max(id) FROM source")) == r.ledger)

        // The same list again: already applied, nothing changes.
        let again = try OffloadedNotesClean.run(list: l, into: t.db, apply: true)
        #expect(again.status == .alreadyApplied && again.stats == r.stats)
    }

    @Test func theLastNameClearsTheNoteAndOnlyTheShownRowStopsBeingASystemLine() throws {
        let (t, photo, dup, canon, _) = try Self.archive(); defer { t.cleanup() }
        let otherSha = try t.db.scalarString("SELECT sha256 FROM media LIMIT 1")!
        try t.db.exec("INSERT INTO attachment(message_id, mime, filename, media_path, bytes, sha256) SELECT \(canon), mime, 'other.jpg', path, bytes, sha256 FROM media WHERE sha256 = '\(otherSha)'")
        // The canonical row is an attachment-only system line with a stale note of its own.
        try t.db.exec("UPDATE message SET kind = 'system', body = NULL, note = '(attachment not on this Mac, offloaded to iCloud: IMG_0001.HEIC)' WHERE id = \(canon)")
        let l = try Self.list(t.dir, [(dup, "IMG_0001.HEIC", photo), (dup, "other.jpg", otherSha), (dup, "IMG_0001.HEIC", photo), (canon, "IMG_0001.HEIC", photo)])
        let r = try OffloadedNotesClean.run(list: l, into: t.db, apply: true)
        #expect(r.stats.shortened == 1 && r.stats.cleared == 2 && r.stats.notListed == 1 && r.stats.systemLinesRestored == 1 && r.stats.messagesChanged == 2)
        #expect(try t.db.scalarString("SELECT note FROM message WHERE id = \(dup)") == nil)
        #expect(try t.db.scalarString("SELECT kind FROM message WHERE id = \(dup)") == "system")     // the duplicate holds no file itself
        #expect(try t.db.scalarString("SELECT note FROM message WHERE id = \(canon)") == nil)
        #expect(try t.db.scalarString("SELECT kind FROM message WHERE id = \(canon)") == nil)       // the shown row has the file
    }

    @Test func aFileUnderAnotherNameNeedsTheListToSayItIsAnAlias() throws {
        let (t, photo, dup, _, _) = try Self.archive(); defer { t.cleanup() }
        // other.jpg is missing; the shown row's only file is IMG_0001.HEIC. A list that points one at the other is not believed.
        let wrong = try Self.list(t.dir, [(dup, "other.jpg", photo)])
        let r = try OffloadedNotesClean.run(list: wrong, into: t.db, apply: false)
        #expect(r.stats.nameDiffers == 1 && r.stats.messagesChanged == 0)
        // With `match` = alias the author vouches for it; the one file then stands for one name, not two.
        let u = t.dir.appendingPathComponent("alias.tsv")
        try ("message_id\tname\tsha256\tmatch\n\(dup)\tother.jpg\t\(photo)\talias\n\(dup)\tIMG_0001.HEIC\t\(photo)\tname\n")
            .write(to: u, atomically: false, encoding: .utf8)
        let a = try OffloadedNotesClean.run(list: u, into: t.db, apply: true)
        #expect(a.stats.shortened == 1 && a.stats.fileUsedUp == 1 && a.stats.cleared == 0)
        #expect(try t.db.scalarString("SELECT note FROM message WHERE id = \(dup)") == "(attachment not on this Mac, offloaded to iCloud: IMG_0001.HEIC)")
        // A later list cannot use the same file again: the earlier run's ledger counts.
        let later = try OffloadedNotesClean.run(list: try Self.list(t.dir, [(dup, "IMG_0001.HEIC", photo)]), into: t.db, apply: true)
        #expect(later.stats.fileUsedUp == 1 && later.stats.messagesChanged == 0)
        #expect(try t.db.scalarString("SELECT note FROM message WHERE id = \(dup)") == "(attachment not on this Mac, offloaded to iCloud: IMG_0001.HEIC)")
    }

    @Test func theExtensionIsPartOfTheName() throws {
        let (t, photo, dup, _, _) = try Self.archive(); defer { t.cleanup() }
        try t.db.exec("UPDATE message SET note = '(attachment not on this Mac, offloaded to iCloud: IMG_0001.pdf)' WHERE id = \(dup)")
        let r = try OffloadedNotesClean.run(list: try Self.list(t.dir, [(dup, "IMG_0001.pdf", photo)]), into: t.db, apply: true)
        #expect(r.stats.nameDiffers == 1 && r.stats.messagesChanged == 0)
    }

    @Test func aClearedNoteIsLoggedAsEmptyAndTheContentHashFollows() throws {
        let (t, photo, dup, _, _) = try Self.archive(); defer { t.cleanup() }
        let note = "(attachment not on this Mac, offloaded to iCloud: IMG_0001.HEIC)"
        try t.db.exec("UPDATE message SET note = '\(note)', body = NULL WHERE id = \(dup)")
        let r = try OffloadedNotesClean.run(list: try Self.list(t.dir, [(dup, "IMG_0001.HEIC", photo)]), into: t.db, apply: true)
        let line = r.ledger.split(separator: "\n")[1].split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        #expect(line[3] == "cleared" && line[6] == note && line[7] == "")
        #expect(try t.db.scalarInt("SELECT content_hash FROM message WHERE id = \(dup)") == Hashing.fnv1a(Hashing.normalizedBody(nil)))
    }

    @Test func anAmbiguousNoteIsLeftExactlyAsItIs() throws {
        let (t, photo, dup, _, _) = try Self.archive(); defer { t.cleanup() }
        // Two readings: "IMG_0001.HEIC, x" + "y.jpg" or "IMG_0001.HEIC" + "x, y.jpg": the remainder differs, so nothing is removed.
        let note = "(2 attachments not on this Mac, offloaded to iCloud: IMG_0001.HEIC, x, y.jpg)"
        try t.db.exec("UPDATE message SET note = '\(note)' WHERE id = \(dup)")
        let r = try OffloadedNotesClean.run(list: try Self.list(t.dir, [(dup, "IMG_0001.HEIC", photo)]), into: t.db, apply: true)
        #expect(r.stats.ambiguous == 1 && r.stats.messagesChanged == 0)
        #expect(try t.db.scalarString("SELECT note FROM message WHERE id = \(dup)") == note)
    }
}
