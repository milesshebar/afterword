import Testing
import Foundation
@testable import ArchiveCore

/// An attachment row Messages never downloaded has a name and a size but no path (`filename` NULL). The message it belongs to is
/// still a message: it is kept with the offloaded note, while the hidden payload rows behind link previews are not attachments.
/// Synthetic data only (555-01xx numbers).
@Suite struct ChatDBNeverDownloadedTests {
    @Test func aPicturelessPathlessAttachmentKeepsItsMessage() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let url = t.dir.appendingPathComponent("chat.db")
        let ns = IOSFixtures.appleNS
        let base = ChatDBFixtures.t
        try ChatDBFixtures.make(at: url) { db in
            try db.exec("ALTER TABLE attachment ADD COLUMN hide_attachment INTEGER DEFAULT 0")
            try db.exec("""
                INSERT INTO handle(id, service) VALUES ('+12125550111','iMessage');
                INSERT INTO chat(guid, style, chat_identifier, service_name, display_name) VALUES ('iMessage;-;+12125550111', 45, '+12125550111', 'iMessage', NULL);
                INSERT INTO chat_handle_join VALUES (1,1);
                INSERT INTO message(guid, text, handle_id, service, date, is_from_me) VALUES
                    ('P-1', char(65532), 1, 'iMessage', \(ns(base)), 0),
                    ('P-2', char(65532), 1, 'iMessage', \(ns(base + 60)), 1),
                    ('P-3', 'with words', 1, 'iMessage', \(ns(base + 120)), 0);
                INSERT INTO chat_message_join VALUES (1,1),(1,2),(1,3);
                INSERT INTO attachment(guid, filename, mime_type, transfer_name, total_bytes, hide_attachment) VALUES
                    ('B1', NULL, 'image/heic', 'IMG_0100.HEIC', 756400, 0),
                    ('B2', NULL, NULL, 'AAAA.pluginPayloadAttachment', 4286, 1),
                    ('B3', NULL, 'image/png', 'shot.png', 4286, 0);
                INSERT INTO message_attachment_join VALUES (1,1), (2,2), (3,3);
                """)
        }
        let s = try t.importChatDB(url, until: nil, attachments: t.dir.appendingPathComponent("none")).stats
        #expect(s.attachmentsReferenced == 2 && s.attachmentsMissing == 2 && s.offloadedNotes == 2)
        #expect(s.emptySkipped == 1)                         // P-2: only a hidden payload, no words
        #expect(try t.db.scalarString("SELECT kind FROM message WHERE source_key = 'ios:P-1'") == "system")
        #expect((try t.db.scalarString("SELECT note FROM message WHERE source_key = 'ios:P-1'") ?? "").contains("IMG_0100.HEIC"))
        #expect(try t.db.scalarInt("SELECT count(*) FROM message WHERE source_key = 'ios:P-2'") == 0)
        #expect((try t.db.scalarString("SELECT note FROM message WHERE source_key = 'ios:P-3'") ?? "").contains("shot.png"))
        #expect(try t.db.scalarString("SELECT body FROM message WHERE source_key = 'ios:P-3'") == "with words")
    }
}

/// A chat.db from OS X 10.7 or 10.8 has no `attachment.transfer_name` (nor `hide_attachment`); it must import, not fail on the query.
@Suite struct OldChatDBSchemaTests {
    @Test func aChatDBWithoutTransferNameStillImports() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let url = t.dir.appendingPathComponent("chat.db")
        let ns = IOSFixtures.appleNS
        let base = ChatDBFixtures.t
        try ChatDBFixtures.make(at: url) { db in
            try db.exec("ALTER TABLE attachment DROP COLUMN transfer_name")
            try db.exec("""
                INSERT INTO handle(id, service) VALUES ('+12125550111','iMessage');
                INSERT INTO chat(guid, style, chat_identifier, service_name, display_name) VALUES ('iMessage;-;+12125550111', 45, '+12125550111', 'iMessage', NULL);
                INSERT INTO chat_handle_join VALUES (1,1);
                INSERT INTO message(guid, text, handle_id, service, date, is_from_me) VALUES
                    ('O-1', 'old hello', 1, 'iMessage', \(ns(base)), 0),
                    ('O-2', char(65532), 1, 'iMessage', \(ns(base + 60)), 0);
                INSERT INTO chat_message_join VALUES (1,1),(1,2);
                INSERT INTO attachment(guid, filename, mime_type) VALUES ('OA1', NULL, 'image/png');
                INSERT INTO message_attachment_join VALUES (2,1);
                """)
        }
        let s = try t.importChatDB(url, until: nil, attachments: t.dir.appendingPathComponent("none")).stats
        #expect(s.messagesParsed == 2)
        #expect(try t.db.scalarString("SELECT body FROM message WHERE source_key = 'ios:O-1'") == "old hello")
    }
}
