import Testing
import Foundation
@testable import ArchiveCore

private func q(_ db: Database, _ sql: String) throws -> Int64 { try db.scalarInt(sql) }
private func qs(_ db: Database, _ sql: String) throws -> String? { try db.scalarString(sql) }

enum HingeFixtures {
    static func row(_ cells: [String]) -> String { cells.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: ",") }

    /// chat rows: (message, action, timestamp, match_id, has_quote); voice rows: (file name, timestamp, action, match_id).
    static func export(chat: [[String]], voice: [[String]] = [], audio: [String: Data] = [:]) -> URL {
        let d = Fixtures.tempDir("hinge")
        let fm = FileManager.default
        try! fm.createDirectory(at: d.appendingPathComponent("chat_message"), withIntermediateDirectories: true)
        let c = ([row(["message", "action", "timestamp", "match_id", "has_quote"])] + chat.map(row)).joined(separator: "\n") + "\n"
        try! c.write(to: d.appendingPathComponent("chat_message/chat_message.csv"), atomically: true, encoding: .utf8)
        try! "A record of messages.".write(to: d.appendingPathComponent("chat_message/chat_message.txt"), atomically: true, encoding: .utf8)
        if !voice.isEmpty {
            try! fm.createDirectory(at: d.appendingPathComponent("chat_voice_note"), withIntermediateDirectories: true)
            let v = ([row(["file_url", "timestamp", "action", "match_id", "has_quote"])]
                     + voice.map { row(["https://media.example.test/video/authenticated/x/\($0[0])", $0[1], $0[2], $0[3], "false"]) }).joined(separator: "\n") + "\n"
            try! v.write(to: d.appendingPathComponent("chat_voice_note/chat_voice_note.csv"), atomically: true, encoding: .utf8)
            for (n, data) in audio { try! data.write(to: d.appendingPathComponent("chat_voice_note/" + n)) }
        }
        return d
    }

    /// Two matches: match_1 (sent and received, one quoting) and match_2; a voice note the voice file calls match_1 that sits
    /// inside match_2's conversation, and one far from every message.
    static func standard() -> URL {
        export(chat: [
            ["hey, \"you\" there?\nsecond line", "sent", "2005-03-01T10:00:00.000Z", "match_1", "false"],
            ["hi back", "received", "2005-03-01T10:05:00.000Z", "match_1", "true"],
            ["  ", "sent", "2005-03-01T10:06:00.000Z", "match_1", "false"],
            ["other match opener", "sent", "2005-04-02T12:00:00.250Z", "match_2", "false"],
            ["other match later", "sent", "2005-04-02T12:03:00.500Z", "match_2", "false"],
        ], voice: [
            ["vn1.aac", "2005-04-02T12:01:30.000Z", "sent", "match_1"],
            ["vn2.aac", "2005-06-01T00:00:00.000Z", "sent", "match_2"],
        ], audio: ["vn1.aac": Data([0xFF, 0xF1, 0x50, 0x80, 1]), "vn2.aac": Data([0xFF, 0xF1, 0x50, 0x80, 2])])
    }
}

@Suite struct HingeImportTests {
    @Test func csvReadsQuotesCommasNewlinesAndCRLF() {
        let rows = HingeImporter.csvRows("\u{FEFF}\"a\",\"b\"\r\n\"x, y\",\"say \"\"hi\"\"\nnext\"\r\nplain,2\n\n")
        #expect(rows == [["a", "b"], ["x, y", "say \"hi\"\nnext"], ["plain", "2"]])
    }

    @Test func detectsAnExportFolderOnly() throws {
        let e = HingeFixtures.standard(); defer { try? FileManager.default.removeItem(at: e) }
        #expect(HingeImporter.detect(e))
        let other = Fixtures.tempDir("nothinge"); defer { try? FileManager.default.removeItem(at: other) }
        #expect(HingeImporter.detect(other) == false)
    }

    @Test func importsMatchesAsThreadsAndPlacesVoiceNotesByTime() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let e = HingeFixtures.standard(); defer { try? FileManager.default.removeItem(at: e) }
        let ledger = e.appendingPathComponent("ledger.tsv")
        let r = try HingeImporter.importExport(at: e, into: t.db, root: t.root, origin: "hinge-test.zip", ledger: ledger)
        #expect(r.status == .imported)
        let s = r.stats
        #expect(s.matches == 2 && s.messages == 5 && s.voiceNotes == 2)
        #expect(s.inserted == 6 && s.sent == 5 && s.received == 1 && s.quoted == 1 && s.leftOutEmpty == 1)
        #expect(s.voiceNotesStored == 2 && s.voiceNotesPlaced == 1 && s.voiceNotesUnplaced == 1 && s.mediaNewFiles == 2)
        #expect(s.threadsNew == 3 && s.people == 3 && !s.incomplete)

        // A match is keyed by its first message's instant, named as the export numbered it.
        #expect(try qs(t.db, "SELECT raw FROM handle WHERE normalized = 'hinge:2005-03-01T10:00:00.000Z' AND kind = 'hinge-match'") == "Hinge match 1")
        #expect(try qs(t.db, "SELECT raw FROM handle WHERE normalized = 'hinge:2005-04-02T12:00:00.250Z'") == "Hinge match 2")
        #expect(try qs(t.db, "SELECT raw FROM handle WHERE normalized = 'hinge:match-unknown'") == "Hinge (match unknown)")
        #expect(try q(t.db, "SELECT count(*) FROM contact_name") == 0)
        #expect(try q(t.db, "SELECT count(*) FROM thread WHERE service = 'hinge' AND origin = 'dm' AND is_group = 0") == 3)
        #expect(try q(t.db, "SELECT count(*) FROM message WHERE service = 'hinge' AND canonical_id IS NULL") == 6)

        // Text kept whole (quotes, newline); direction from the action; the received row has the match as sender.
        #expect(try qs(t.db, "SELECT body FROM message WHERE ts_ms = 1109671200000") == "hey, \"you\" there?\nsecond line")
        #expect(try q(t.db, "SELECT count(*) FROM message WHERE body = 'hi back' AND is_from_me = 0 AND sender_handle_id = (SELECT id FROM handle WHERE normalized = 'hinge:2005-03-01T10:00:00.000Z')") == 1)
        #expect(try q(t.db, "SELECT ts_ms FROM message WHERE body = 'other match opener'") == 1112443200250)

        // vn1 is in match_2's conversation (the voice file's own "match_1" is ignored); vn2 is near nothing.
        let vn1Thread = try q(t.db, "SELECT m.thread_id FROM message m JOIN attachment a ON a.message_id = m.id WHERE a.filename = 'vn1.aac'")
        #expect(vn1Thread == (try q(t.db, "SELECT thread_id FROM message WHERE body = 'other match opener'")))
        #expect(try q(t.db, "SELECT count(*) FROM message m JOIN attachment a ON a.message_id = m.id JOIN thread_member tm ON tm.thread_id = m.thread_id JOIN handle h ON h.id = tm.handle_id WHERE a.filename = 'vn2.aac' AND h.normalized = 'hinge:match-unknown'") == 1)
        #expect(try qs(t.db, "SELECT mime FROM attachment WHERE filename = 'vn1.aac'") == "audio/aac")
        #expect(try q(t.db, "SELECT count(*) FROM message m JOIN attachment a ON a.message_id = m.id WHERE m.body IS NULL") == 2)
        for p in [try qs(t.db, "SELECT media_path FROM attachment WHERE filename = 'vn1.aac'")!, try qs(t.db, "SELECT media_path FROM attachment WHERE filename = 'vn2.aac'")!] { #expect(FileManager.default.fileExists(atPath: t.root.resolve(relativePath: p).path)) }

        // One ledger line per row read, with the voice notes' placement.
        let lines = try String(contentsOf: ledger, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 1 + 7)
        #expect(lines.contains { $0.hasPrefix("voice:match_1->match_2\t") && $0.contains("\tnew-voice-placed-by-time\t") })
        #expect(lines.contains { $0.hasPrefix("voice:match_2->unknown\t") && $0.contains("\tnew-voice-match-unknown\t") })
        #expect(lines.filter { $0.contains("\tleft-out-empty\t") }.count == 1)

        // The same export again: nothing.
        #expect(try HingeImporter.importExport(at: e, into: t.db, root: t.root).status == .alreadyImported)
        #expect(try q(t.db, "SELECT count(*) FROM message WHERE service = 'hinge'") == 6)
    }

    @Test func aLaterExportNumberedDifferentlyAddsOnlyWhatIsNew() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let e = HingeFixtures.standard(); defer { try? FileManager.default.removeItem(at: e) }
        _ = try HingeImporter.importExport(at: e, into: t.db, root: t.root)
        // match_1 unmatched (gone); old match_2 is now match_1, with one more message and the same voice note.
        let later = HingeFixtures.export(chat: [
            ["other match opener", "sent", "2005-04-02T12:00:00.250Z", "match_1", "false"],
            ["other  match\nlater", "sent", "2005-04-02T12:03:00.500Z", "match_1", "false"],
            ["a new one", "sent", "2005-04-03T09:00:00.000Z", "match_1", "false"],
        ], voice: [["vn1.aac", "2005-04-02T12:01:30.000Z", "sent", "match_1"]], audio: ["vn1.aac": Data([0xFF, 0xF1, 0x50, 0x80, 1])])
        defer { try? FileManager.default.removeItem(at: later) }
        let r = try HingeImporter.importExport(at: later, into: t.db, root: t.root)
        #expect(r.status == .imported)
        #expect(r.stats.inserted == 1 && r.stats.heldMatches == 3 && r.stats.threadsNew == 0 && r.stats.mediaNewFiles == 0)
        #expect(try q(t.db, "SELECT count(*) FROM message WHERE service = 'hinge'") == 7)
        #expect(try q(t.db, "SELECT count(DISTINCT thread_id) FROM message WHERE body IN ('other match opener', 'a new one')") == 1)
    }

    @Test func voiceNoteAmongTwoMatchesIsNotGuessed() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let e = HingeFixtures.export(chat: [
            ["to a", "sent", "2005-03-01T10:00:00Z", "match_1", "false"],
            ["to b", "sent", "2005-03-01T10:04:00Z", "match_2", "false"],
        ], voice: [["vn.aac", "2005-03-01T10:02:00Z", "sent", "match_1"]], audio: ["vn.aac": Data([0xFF, 0xF1, 9])])
        defer { try? FileManager.default.removeItem(at: e) }
        let r = try HingeImporter.importExport(at: e, into: t.db, root: t.root)
        #expect(r.stats.voiceNotesUnplaced == 1 && r.stats.voiceNotesPlaced == 0)
    }

    @Test func anUnknownActionOrMissingFileWritesNothingUnlessAllowed() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let e = HingeFixtures.export(chat: [
            ["fine", "sent", "2005-03-01T10:00:00Z", "match_1", "false"],
            ["odd", "liked", "2005-03-01T10:01:00Z", "match_1", "false"],
        ], voice: [["gone.aac", "2005-03-01T10:00:30Z", "sent", "match_1"]])
        defer { try? FileManager.default.removeItem(at: e) }
        let dry = try HingeImporter.importExport(at: e, into: t.db, root: t.root, dryRun: true)
        #expect(dry.status == .dryRun && dry.stats.incomplete && dry.stats.leftOutUnknownAction == 1 && dry.stats.voiceNotesMissing == 1)
        #expect(try q(t.db, "SELECT count(*) FROM message") == 0 && (try q(t.db, "SELECT count(*) FROM source")) == 0)
        #expect(throws: ArchiveError.self) { try HingeImporter.importExport(at: e, into: t.db, root: t.root) }
        #expect(try q(t.db, "SELECT count(*) FROM message") == 0)
        let r = try HingeImporter.importExport(at: e, into: t.db, root: t.root, allowIncomplete: true)
        #expect(r.stats.inserted == 1)
    }

    @Test func hingeIsItsOwnService() {
        #expect(ServiceKey.of(messageService: "hinge") == .hinge)
        #expect(ServiceKey.hinge.label == "Hinge")
    }
}
