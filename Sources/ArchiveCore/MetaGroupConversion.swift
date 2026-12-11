import Foundation

/// Brings Messenger and Instagram threads imported before the importer read group chats from the export's own say up to what it
/// stores now (`MetaImporter.exportMarksGroup`):
/// - a thread the export marks as a group (two or more participants besides the owner, a group invite link, a line about the group's
///   membership or name; not a Marketplace conversation) is a group, even when every other member showed as one anonymous name, and
///   takes the export's title when it has none (never a title made of anonymous names);
/// - a group's lines with no sender name, stored with no sender, go to the thread's own "No name" placeholder handle (system lines
///   stay as they are);
/// - two threads of one folder id (a later export stored a second, one-to-one copy of a group whose members had gone anonymous) become
///   one: the copy's rows move into the older thread, a row the older thread already has (same direction, same text and files, within
///   2 s) is linked to it as a duplicate, and the copy is removed.
/// Nothing else changes: no message text, time or existing sender, no row is deleted. `plan` reads only; `apply` writes the plan in one
/// transaction. Thread folders are read from the exports given (folder ids are stable across exports of one account).
public enum MetaGroupConversion {
    /// What one export's thread folder says.
    public struct FolderShape: Sendable {
        public var service: MetaService
        public var folder: String
        public var externalID: String
        public var signals: MetaImporter.GroupSignals
        public var marksGroup: Bool
        /// The export's title when it can name the group (not a participant list, not anonymous names).
        public var title: String?
    }

    public struct ThreadPlan: Sendable {
        public var threadID: Int64
        public var service: String
        public var externalID: String
        public var folders: [String] = []
        public var wasGroup: Bool
        public var becomesGroup: Bool
        /// Why it becomes a group ("participants", "invite link", "membership lines"), empty when it was one.
        public var reason: String = ""
        public var oldTitle: String?
        public var newTitle: String?
        /// Rows with no sender, not from the owner, not system lines: all of them, and the canonical ones.
        public var noNameRows = 0
        public var noNameCanonical = 0
        /// This thread is a second copy of `mergeInto` (same folder id): its rows move there.
        public var mergeInto: Int64?
        public var messages = 0
        public var canonical = 0
        /// Members before (normalized), so the caller can name the handles that leave the people list.
        public var members: [String] = []
        public var changes: Bool { (becomesGroup && !wasGroup) || newTitle != nil || noNameRows > 0 || mergeInto != nil }
    }

    public struct Plan: Sendable {
        public var threads: [ThreadPlan] = []
        public var foldersScanned = 0
        public var foldersWithoutThread = 0
        public var exports: [String] = []
    }

    public struct Report: Sendable {
        public var flipped = 0, titled = 0, noNameThreads = 0, noNameRows = 0, handlesCreated = 0
        public var merged = 0, rowsMoved = 0, rowsLinked = 0, rekeyed = 0
    }

    // MARK: reading the exports

    /// Every thread folder of one export, with what it says about being a group. `me` names the owner when the export cannot.
    public static func scan(exportRoot: URL, service: MetaService, me: String? = nil, progress: ((Int, Int) -> Void)? = nil) throws -> [FolderShape] {
        let folders = MetaImporter.enumerate(service: service, exportRoot: exportRoot)
        let meName = try MetaImporter.detectMe(service: service, folders: folders, options: MetaImportOptions(me: me))
        let meFold = ServiceHandle.foldName(meName)
        var out: [FolderShape] = []
        for (i, f) in folders.enumerated() {
            var pages: [MetaFile] = []
            var title = ""
            for u in f.files {
                let page = MetaFileParser.parse(data: try Data(contentsOf: u, options: .alwaysMapped))
                if title.isEmpty { title = page.title.trimmingCharacters(in: .whitespacesAndNewlines) }
                pages.append(page)
            }
            let g = MetaImporter.groupSignals(pages: pages, title: title, meFold: meFold, service: service)
            let usable = !title.isEmpty && !title.hasPrefix("Participants:") && !MetaImporter.isPlaceholderTitle(title)
            out.append(FolderShape(service: service, folder: f.name, externalID: f.externalID, signals: g, marksGroup: MetaImporter.exportMarksGroup(g),
                                   title: usable ? title : nil))
            progress?(i + 1, folders.count)
        }
        return out
    }

    // MARK: planning

    static let metaSourceKinds = "('messenger-thread', 'instagram-thread')"
    static let noNameRowFilter = "sender_handle_id IS NULL AND is_from_me = 0 AND (kind IS NULL OR kind <> 'system') AND source_id IN (SELECT id FROM source WHERE kind IN \(metaSourceKinds))"

    /// What would change, from the scanned folders (first export first: its title wins) and the archive. Reads only.
    public static func plan(shapes: [FolderShape], db: Database) throws -> Plan {
        var plan = Plan()
        plan.foldersScanned = shapes.count
        var byKey: [String: ThreadPlan] = [:]          // "<service>|<external id>|<thread id>"
        let threads = try db.prepare("SELECT id, is_group, title FROM thread WHERE service = ? AND external_id = ? ORDER BY id")
        func entry(_ id: Int64, _ service: String, _ ext: String, _ isGroup: Bool, _ title: String?) -> String {
            let k = "\(service)|\(ext)|\(id)"
            if byKey[k] == nil { byKey[k] = ThreadPlan(threadID: id, service: service, externalID: ext, wasGroup: isGroup, becomesGroup: isGroup, oldTitle: title) }
            return k
        }
        for s in shapes {
            threads.bind(1, s.service.rawValue).bind(2, s.externalID)
            var found = false
            while try threads.step() {
                found = true
                let k = entry(threads.int(0), s.service.rawValue, s.externalID, threads.int(1) != 0, threads.string(2))
                var t = byKey[k]!
                if !t.folders.contains(s.folder) { t.folders.append(s.folder) }
                if s.marksGroup && !t.becomesGroup {
                    t.becomesGroup = true
                    t.reason = s.signals.participantsBesidesMe >= 2 ? "participants" : s.signals.inviteLink ? "invite link" : "membership lines"
                }
                if t.newTitle == nil, t.oldTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true, let title = s.title { t.newTitle = title }
                byKey[k] = t
            }
            threads.reset()
            if !found { plan.foldersWithoutThread += 1 }
        }
        // groups already stored as groups whose no-name lines have no sender (their folders need not be in the exports given)
        let grp = try db.prepare("""
            SELECT DISTINCT t.id, t.service, t.external_id, t.title FROM thread t JOIN message m ON m.thread_id = t.id
            WHERE t.is_group = 1 AND t.service IN ('messenger', 'instagram') AND t.external_id IS NOT NULL AND m.\(noNameRowFilter)
            """)
        while try grp.step() { _ = entry(grp.int(0), grp.string(1) ?? "", grp.string(2) ?? "", true, grp.string(3)) }
        // a title is only ever added to a thread that ends up a group
        for k in byKey.keys where !byKey[k]!.becomesGroup { byKey[k]!.newTitle = nil }
        // second copies of one folder id: every Meta thread sharing it, matched or not
        let dups = try db.prepare("""
            SELECT service, external_id, group_concat(id) FROM thread WHERE service IN ('messenger', 'instagram') AND external_id IS NOT NULL
            GROUP BY service, external_id HAVING count(*) > 1
            """)
        let one = try db.prepare("SELECT is_group, title FROM thread WHERE id = ?")
        while try dups.step() {
            let service = dups.string(0) ?? "", ext = dups.string(1) ?? ""
            let ids = (dups.string(2) ?? "").split(separator: ",").compactMap { Int64($0) }.sorted()
            for id in ids where byKey["\(service)|\(ext)|\(id)"] == nil {
                one.bind(1, id)
                if try one.step() { _ = entry(id, service, ext, one.int(0) != 0, one.string(1)) }
                one.reset()
            }
            // the folder's shape decides for all its copies
            let ks = ids.map { "\(service)|\(ext)|\($0)" }
            if ks.contains(where: { byKey[$0]!.becomesGroup }) {
                let reason = ks.compactMap { byKey[$0]!.reason.isEmpty ? nil : byKey[$0]!.reason }.first ?? "a copy is a group"
                for k in ks where !byKey[k]!.becomesGroup { byKey[k]!.becomesGroup = true; byKey[k]!.reason = reason }
            }
            for k in ks.dropFirst() { byKey[k]!.mergeInto = ids[0] }
            if byKey[ks[0]]!.newTitle == nil, byKey[ks[0]]!.oldTitle == nil, let t = ks.compactMap({ byKey[$0]!.newTitle ?? byKey[$0]!.oldTitle }).first {
                byKey[ks[0]]!.newTitle = t
            }
        }
        // counts, members
        let nn = try db.prepare("SELECT count(*), coalesce(sum(canonical_id IS NULL), 0) FROM message WHERE thread_id = ? AND \(noNameRowFilter)")
        let cnt = try db.prepare("SELECT count(*), coalesce(sum(canonical_id IS NULL), 0) FROM message WHERE thread_id = ?")
        let mem = try db.prepare("SELECT h.normalized FROM thread_member tm JOIN handle h ON h.id = tm.handle_id WHERE tm.thread_id = ? ORDER BY h.id")
        for k in byKey.keys {
            var t = byKey[k]!
            cnt.bind(1, t.threadID); if try cnt.step() { t.messages = Int(cnt.int(0)); t.canonical = Int(cnt.int(1)) }; cnt.reset()
            if t.becomesGroup {
                nn.bind(1, t.threadID); if try nn.step() { t.noNameRows = Int(nn.int(0)); t.noNameCanonical = Int(nn.int(1)) }; nn.reset()
            }
            mem.bind(1, t.threadID); while try mem.step() { t.members.append(mem.string(0) ?? "") }; mem.reset()
            byKey[k] = t
        }
        plan.threads = byKey.values.filter(\.changes).sorted { $0.threadID < $1.threadID }
        return plan
    }

    // MARK: applying

    /// Writes `plan` in one transaction (the caller holds the archive's writer lock).
    @discardableResult
    public static func apply(_ plan: Plan, db: Database) throws -> Report {
        var r = Report()
        try db.transaction {
            let move = try db.prepare("UPDATE message SET thread_id = ? WHERE thread_id = ?")
            let copyMembers = try db.prepare("INSERT OR IGNORE INTO thread_member(thread_id, handle_id) SELECT ?, handle_id FROM thread_member WHERE thread_id = ?")
            let dropMembers = try db.prepare("DELETE FROM thread_member WHERE thread_id = ?")
            let dropThread = try db.prepare("DELETE FROM thread WHERE id = ?")
            // 1. second copies into the first: move, then link each moved row the first thread already had
            for t in plan.threads {
                guard let keep = t.mergeInto else { continue }
                let moved = try ids(db, "SELECT id FROM message WHERE thread_id = \(t.threadID) AND canonical_id IS NULL ORDER BY ts_ms, id")
                let total = try db.scalarInt("SELECT count(*) FROM message WHERE thread_id = \(t.threadID)")
                move.bind(1, keep).bind(2, t.threadID); try move.run()
                copyMembers.bind(1, keep).bind(2, t.threadID); try copyMembers.run()
                dropMembers.bind(1, t.threadID); try dropMembers.run()
                dropThread.bind(1, t.threadID); try dropThread.run()
                r.merged += 1; r.rowsMoved += Int(total)
                r.rowsLinked += try linkDuplicates(db, thread: keep, moved: moved)
            }
            // 2. groups and titles
            let flip = try db.prepare("UPDATE thread SET is_group = 1 WHERE id = ? AND is_group = 0")
            let title = try db.prepare("UPDATE thread SET title = ? WHERE id = ? AND (title IS NULL OR trim(title) = '')")
            for t in plan.threads where t.mergeInto == nil {
                if t.becomesGroup && !t.wasGroup { flip.bind(1, t.threadID); try flip.run(); r.flipped += db.changes > 0 ? 1 : 0 }
                if let n = t.newTitle { title.bind(1, n).bind(2, t.threadID); try title.run(); r.titled += db.changes > 0 ? 1 : 0 }
            }
            // 3. no-name lines (after the merges: the moved rows are counted on the thread they now sit in)
            let insHandle = try db.prepare("INSERT OR IGNORE INTO handle(raw, normalized, kind) VALUES (?,?,?)")
            let selHandle = try db.prepare("SELECT id FROM handle WHERE normalized = ?")
            let insName = try db.prepare("INSERT OR IGNORE INTO contact_name(handle_id, name, origin, priority) VALUES (?,?,?,?)")
            let insMember = try db.prepare("INSERT OR IGNORE INTO thread_member(thread_id, handle_id) VALUES (?,?)")
            let repoint = try db.prepare("UPDATE message SET sender_handle_id = ? WHERE thread_id = ? AND \(noNameRowFilter)")
            let targets = Set(plan.threads.filter { $0.becomesGroup }.map { $0.mergeInto ?? $0.threadID })
            let svcOf = Dictionary(plan.threads.map { ($0.mergeInto ?? $0.threadID, ($0.service, $0.externalID)) }, uniquingKeysWith: { a, _ in a })
            for tid in targets.sorted() {
                guard let (svc, ext) = svcOf[tid], let service = MetaService(rawValue: svc) else { continue }
                let n = try db.scalarInt("SELECT count(*) FROM message WHERE thread_id = \(tid) AND \(noNameRowFilter)")
                guard n > 0 else { continue }
                let h = service.handle(name: MetaPlaceholder.noNameLabel, unique: ext)
                insHandle.bind(1, h.raw).bind(2, h.normalized).bind(3, h.kind.rawValue); try insHandle.run()
                r.handlesCreated += db.changes > 0 ? 1 : 0
                selHandle.bind(1, h.normalized); _ = try selHandle.step(); let hid = selHandle.int(0); selHandle.reset()
                insName.bind(1, hid).bind(2, MetaPlaceholder.noNameLabel).bind(3, service.nameOrigin).bind(4, ContactPriority.androidXML); try insName.run()
                insMember.bind(1, tid).bind(2, hid); try insMember.run()
                repoint.bind(1, hid).bind(2, tid); try repoint.run()
                r.noNameThreads += 1; r.noNameRows += db.changes
            }
            // 4. keys: a group's key is its member set and its folder id, as the importer writes it (only when no other thread has it)
            let rekey = try db.prepare("UPDATE thread SET key = ? WHERE id = ? AND key <> ? AND NOT EXISTS (SELECT 1 FROM thread o WHERE o.key = ?)")
            let mem = try db.prepare("SELECT h.normalized FROM thread_member tm JOIN handle h ON h.id = tm.handle_id WHERE tm.thread_id = ?")
            for tid in targets.sorted() {
                guard let (_, ext) = svcOf[tid] else { continue }
                var ns: [String] = []
                mem.bind(1, tid); while try mem.step() { ns.append(mem.string(0) ?? "") }; mem.reset()
                let key = ThreadKey.key(for: ns) + "|" + ext
                rekey.bind(1, key).bind(2, tid).bind(3, key).bind(4, key); try rekey.run()
                r.rekeyed += db.changes > 0 ? 1 : 0
            }
        }
        return r
    }

    private static func ids(_ db: Database, _ sql: String) throws -> [Int64] {
        let st = try db.prepare(sql)
        var out: [Int64] = []
        while try st.step() { out.append(st.int(0)) }
        return out
    }

    /// Links each moved canonical row to a canonical row of the thread from another source with the same direction, text and files
    /// within 2 s (each such row taken once). The thread's own row stays canonical: it came from the earlier import.
    static func linkDuplicates(_ db: Database, thread: Int64, moved: [Int64]) throws -> Int {
        guard !moved.isEmpty else { return 0 }
        let movedSet = Set(moved)
        let row = try db.prepare("SELECT ts_ms, is_from_me, content_hash, att_hash, source_id FROM message WHERE id = ?")
        let cand = try db.prepare("""
            SELECT id FROM message WHERE thread_id = ? AND canonical_id IS NULL AND ts_ms BETWEEN ? AND ? AND is_from_me = ? AND content_hash = ?
              AND att_hash IS ? AND source_id <> ? ORDER BY abs(ts_ms - ?), id
            """)
        let link = try db.prepare("UPDATE message SET canonical_id = ? WHERE id = ? OR canonical_id = ?")
        var claimed = Set<Int64>(), linked = 0
        for id in moved {
            row.bind(1, id)
            guard try row.step() else { row.reset(); continue }
            let ts = row.int(0), me = row.int(1), ch = row.int(2), ah = row.optInt(3), src = row.int(4)
            row.reset()
            cand.bind(1, thread).bind(2, ts - 2000).bind(3, ts + 2000).bind(4, me).bind(5, ch).bind(6, ah).bind(7, src).bind(8, ts)
            var target: Int64?
            while try cand.step() {
                let c = cand.int(0)
                if !movedSet.contains(c) && !claimed.contains(c) { target = c; break }
            }
            cand.reset()
            guard let k = target else { continue }
            claimed.insert(k)
            link.bind(1, k).bind(2, id).bind(3, id); try link.run()
            linked += 1
        }
        return linked
    }
}
