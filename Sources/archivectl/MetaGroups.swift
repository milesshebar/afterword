import Foundation
import ArchiveCore

/// `archivectl meta-groups`: the conversion of threads imported before the importer's group rule (`MetaGroupConversion`).
func runMetaGroups(args rest: [String], root: ArchiveRoot) throws {
    var args = rest
    let dry = args.contains("--dry-run"), apply = args.contains("--apply"), list = args.contains("--list")
    args.removeAll { ["--dry-run", "--apply", "--list"].contains($0) }
    var me: String?
    if let i = args.firstIndex(of: "--me") {
        guard i + 1 < args.count else { eprint("--me needs your display name"); exit(2) }
        me = args[i + 1]; args.removeSubrange(i...(i + 1))
    }
    guard dry != apply else { eprint("meta-groups needs exactly one of --dry-run or --apply"); exit(2) }
    guard !args.isEmpty else { eprint("meta-groups needs one or more Meta export roots"); exit(2) }
    var shapes: [MetaGroupConversion.FolderShape] = []
    var roots: [String] = []
    for a in args {
        let u = URL(fileURLWithPath: (a as NSString).expandingTildeInPath)
        let found = MetaImporter.detectAll(u)
        guard !found.isEmpty else { eprint("no Messenger or Instagram export at \(a)"); exit(2) }
        for e in found {
            let s = try MetaGroupConversion.scan(exportRoot: e.root, service: e.service, me: me) { done, total in
                if done % 500 == 0 || done == total { eprint("  \(e.service.label) \(e.root.lastPathComponent): \(done)/\(total) folders") }
            }
            shapes += s
            roots.append("\(e.service.label) \(e.root.path): \(s.count) folders, \(s.filter(\.marksGroup).count) marked as groups")
        }
    }
    let db = try Schema.openArchive(root: root, readOnly: dry)      // a dry run opens read-only: it never migrates the archive
    let plan = try MetaGroupConversion.plan(shapes: shapes, db: db)
    let overrides = PeopleOverrides.read(root: root)

    print("archive: \(root.url.path)")
    for r in roots { print("export: \(r)") }
    print("folders read \(plan.foldersScanned), with no thread in the archive \(plan.foldersWithoutThread)")
    let ts = plan.threads
    let flips = ts.filter { $0.becomesGroup && !$0.wasGroup && $0.mergeInto == nil }
    var byReason: [String: Int] = [:]
    for t in flips { byReason[t.reason, default: 0] += 1 }
    print("threads to change: \(ts.count)")
    print("  one-to-one -> group: \(flips.count) threads, \(flips.reduce(0) { $0 + $1.canonical }) canonical messages ("
          + byReason.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ") + ")")
    print("  titles from the export: \(ts.filter { $0.newTitle != nil && $0.mergeInto == nil }.count)")
    let nn = ts.filter { $0.noNameRows > 0 }
    print("  no-name lines -> \"No name\" placeholder: \(nn.count) threads, \(nn.reduce(0) { $0 + $1.noNameRows }) rows (\(nn.reduce(0) { $0 + $1.noNameCanonical }) canonical)")
    let merges = ts.filter { $0.mergeInto != nil }
    print("  second copies folded into the first: \(merges.count) threads, \(merges.reduce(0) { $0 + $1.messages }) rows (" + merges.map { "\($0.threadID) -> \($0.mergeInto!)" }.joined(separator: ", ") + ")")

    // handles whose only one-to-one thread becomes a group leave the people list
    var leaving: [(handle: String, threads: [Int64])] = []
    let flipped = Set(ts.filter { $0.becomesGroup && !$0.wasGroup }.map(\.threadID))
    let still = try oneToOneThreads(db: db)
    var seen = Set<String>()
    for t in ts where flipped.contains(t.threadID) {
        for h in t.members where seen.insert(h).inserted {
            let rest = (still[h] ?? []).filter { !flipped.contains($0) }
            if rest.isEmpty { leaving.append((h, still[h] ?? [])) }
        }
    }
    let corrected = leaving.filter { l in
        overrides.links.contains { $0.contains(l.handle) } || overrides.renames[l.handle] != nil || overrides.hidden.contains(l.handle) || overrides.detached.contains(l.handle)
    }
    print("handles that leave the people list (their one-to-one threads become groups): \(leaving.count); with corrections in people.sqlite: \(corrected.count)")
    for l in corrected {
        var what: [String] = []
        let links = overrides.links.filter { $0.contains(l.handle) }.count
        if links > 0 { what.append("\(links) links") }
        if let r = overrides.renames[l.handle] { what.append("renamed \"\(r.name)\"") }
        if overrides.hidden.contains(l.handle) { what.append("hidden") }
        if overrides.detached.contains(l.handle) { what.append("split off") }
        if overrides.groups[l.handle] != nil { what.append("a group chat set by hand") }
        print("  \(l.handle)  threads \(l.threads.map(String.init).joined(separator: ","))  " + what.joined(separator: ", "))
    }
    if list {
        print("threads:")
        for t in ts {
            var parts: [String] = []
            if t.becomesGroup && !t.wasGroup { parts.append("-> group (\(t.reason))") }
            if t.newTitle != nil { parts.append("titled") }
            if t.noNameRows > 0 { parts.append("no-name \(t.noNameRows) (\(t.noNameCanonical) canonical)") }
            if let m = t.mergeInto { parts.append("folded into \(m)") }
            print("  \(t.threadID)\t\(t.service)\t\(t.folders.first ?? t.externalID)\t\(t.canonical)/\(t.messages)\t" + parts.joined(separator: "; "))
        }
    }
    guard apply else { print("dry run: nothing written"); return }
    let r = try MetaGroupConversion.apply(plan, db: db)
    try? db.exec("PRAGMA wal_checkpoint(TRUNCATE)")
    print("applied: \(r.flipped) threads made groups, \(r.titled) titled, \(r.noNameRows) no-name rows in \(r.noNameThreads) threads (\(r.handlesCreated) new handles), "
          + "\(r.merged) copies folded (\(r.rowsMoved) rows moved, \(r.rowsLinked) linked as duplicates), \(r.rekeyed) keys rewritten")
}

/// Normalized handle -> its one-to-one threads with messages.
private func oneToOneThreads(db: Database) throws -> [String: [Int64]] {
    let st = try db.prepare("""
        SELECT h.normalized, t.id FROM thread t JOIN thread_member tm ON tm.thread_id = t.id JOIN handle h ON h.id = tm.handle_id
        WHERE t.is_group = 0 AND EXISTS (SELECT 1 FROM message m WHERE m.thread_id = t.id)
        """)
    var out: [String: [Int64]] = [:]
    while try st.step() { out[st.string(0) ?? "", default: []].append(st.int(1)) }
    return out
}
