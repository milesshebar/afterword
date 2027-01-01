import Foundation

/// `--place-orphans`: where a deleted message that names no chat, no recipient and no placeable message it replies to probably went,
/// by who answered it. Orphans that reply to one another were in one conversation, so they are judged together, on all their evidence:
///   - inline replies to them (`thread_originator_guid`) that the archive holds: the conversation holding those replies;
///   - else the tapbacks other people put on them: the one-to-one Messages conversation with that person, when one person reacted and
///     there is exactly one.
/// Replies in two conversations, tapbacks from two people, a tapback from someone who is not in the conversation that holds the
/// replies, or one the phone files under a group chat: no answer, so the whole set stays in "Recipient unknown".
/// This is an inference: a phone that kept neither the chat of the message nor that of the answer cannot tell a group from a
/// one-to-one chat.
enum OrphanAnswers {
    enum By: String, Sendable {
        case reply, tapback, linked
        var words: String { switch self { case .reply: "a reply"; case .tapback: "a tapback"; case .linked: "a linked message" } }
        /// The `--ledger` decision of a row placed this way.
        var decision: String { switch self { case .reply: "new-answered-by-reply"; case .tapback: "new-answered-by-tapback"; case .linked: "new-answered-linked" } }
    }
    /// `evidence`: guids of the rows that answered (or, `linked`, of the orphan's own set or the placed row it replies to).
    struct Place: Sendable { var thread: Int64; var by: By; var evidence: [String] }

    /// Guids earlier imports placed by inference, from the lists they stored in `import_ledger`.
    static func placedEarlier(_ archive: Database) throws -> Set<String> {
        guard try archive.tableExists("import_ledger") else { return [] }
        var out = Set<String>()
        let st = try archive.prepare("SELECT l.body FROM import_ledger l JOIN source s ON s.id = l.source_id WHERE s.kind = ?")
        st.bind(1, MacChatDBImporter.kind)
        while try st.step() {
            let lines = (st.string(0) ?? "").split(separator: "\n")
            guard lines.first.map(String.init) == MacChatDBImporter.answerLedgerHeader else { continue }
            for l in lines.dropFirst() {
                let f = l.split(separator: "\t", omittingEmptySubsequences: false)
                if f.count > 1 { out.insert(String(f[1])) }
            }
        }
        return out
    }

    /// The orphans an answer places. Call it once every other row of the snapshot is stored.
    static func places(for orphans: [(guid: String, repliesTo: String?)], chat: Database, archive: Database,
                       handles: [Int64: String], chatMembers: [Int64: [String]]) throws -> [String: Place] {
        var parent: [String: String] = [:]
        for o in orphans { parent[o.guid] = o.guid }
        func root(_ g: String) -> String {
            var r = g
            while let p = parent[r], p != r { r = p }
            parent[g] = r
            return r
        }
        for o in orphans { if let to = o.repliesTo, parent[to] != nil { parent[root(o.guid)] = root(to) } }

        struct Evidence { var threads = Set<Int64>(); var people = Set<String>(); var groupChat = false }
        var sets: [String: Evidence] = [:]                     // by set
        var replies: [String: [String]] = [:], taps: [String: [String]] = [:]      // by orphan: the guids that answered it

        if try chat.hasColumn("message", "thread_originator_guid") {
            let holding = try archive.prepare("""
                SELECT c.thread_id FROM message m JOIN message c ON c.id = coalesce(m.canonical_id, m.id) JOIN thread t ON t.id = c.thread_id
                WHERE m.source_key = ? AND t.key != ?
                """)
            let st = try chat.prepare("SELECT guid, thread_originator_guid FROM message WHERE thread_originator_guid IS NOT NULL ORDER BY ROWID")
            while try st.step() {
                guard let guid = st.string(0)?.nilIfEmpty, let to = st.string(1), parent[to] != nil, parent[guid] == nil else { continue }
                holding.bind(1, "ios:" + guid).bind(2, MacChatDBImporter.recipientUnknownKey)
                var held = false
                while try holding.step() { sets[root(to), default: Evidence()].threads.insert(holding.int(0)); held = true }
                holding.reset()
                if held { replies[to, default: []].append(guid) }
            }
        }
        if try chat.hasColumn("message", "associated_message_guid") {
            let st = try chat.prepare("""
                SELECT m.guid, m.associated_message_guid, m.handle_id,
                       (SELECT chat_id FROM chat_message_join j WHERE j.message_id = m.ROWID ORDER BY chat_id LIMIT 1)
                FROM message m WHERE m.associated_message_type >= 2000 AND m.associated_message_type < 4000 AND m.is_from_me = 0 ORDER BY m.ROWID
                """)
            while try st.step() {
                guard let to = st.string(1).map(IOSBackupImporter.tapbackTarget), parent[to] != nil,
                      let raw = handles[st.int(2)], let person = HandleNormalizer.normalize(raw)?.normalized else { continue }
                let set = root(to)
                sets[set, default: Evidence()].people.insert(person)
                if let c = st.optInt(3), (chatMembers[c]?.count ?? 0) > 1 { sets[set]?.groupChat = true }
                taps[to, default: []].append(st.string(0) ?? "")
            }
        }

        let member = try archive.prepare("SELECT 1 FROM thread_member tm JOIN handle h ON h.id = tm.handle_id WHERE tm.thread_id = ? AND h.normalized = ?")
        let oneToOne = try archive.prepare("""
            SELECT t.id FROM thread t JOIN thread_member tm ON tm.thread_id = t.id JOIN handle h ON h.id = tm.handle_id
            WHERE h.normalized = ? AND t.is_group = 0 AND t.service IS NULL AND t.key != ?
            """)
        func conversation(_ e: Evidence) throws -> Int64? {
            if e.threads.count > 1 { return nil }
            if let t = e.threads.first {
                for p in e.people {
                    member.bind(1, t).bind(2, p)
                    defer { member.reset() }
                    guard try member.step() else { return nil }
                }
                return t
            }
            guard e.people.count == 1, !e.groupChat, let p = e.people.first else { return nil }
            oneToOne.bind(1, p).bind(2, MacChatDBImporter.recipientUnknownKey)
            defer { oneToOne.reset() }
            var found: [Int64] = []
            while try oneToOne.step() { found.append(oneToOne.int(0)) }
            return found.count == 1 ? found[0] : nil
        }
        var decided: [String: Int64] = [:]
        for (set, e) in sets { decided[set] = try conversation(e) }

        var answering: [String: [String]] = [:]                // set -> the orphans of it that were answered
        for o in orphans where replies[o.guid] != nil || taps[o.guid] != nil { answering[root(o.guid), default: []].append(o.guid) }
        var out: [String: Place] = [:]
        for o in orphans {
            guard let t = decided[root(o.guid)] else { continue }
            if let r = replies[o.guid] { out[o.guid] = Place(thread: t, by: .reply, evidence: r) }
            else if let r = taps[o.guid] { out[o.guid] = Place(thread: t, by: .tapback, evidence: r) }
            else { out[o.guid] = Place(thread: t, by: .linked, evidence: answering[root(o.guid)] ?? []) }
        }
        return out
    }
}
