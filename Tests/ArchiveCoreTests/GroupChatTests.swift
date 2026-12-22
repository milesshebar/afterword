import Testing
import Foundation
@testable import ArchiveCore

// Group chats whose other members all show as one anonymous name ("Facebook user"): the importer stores them as groups by the
// export's own say, with a second placeholder for lines that carry no name; older archives are brought up to that by
// MetaGroupConversion; and a placeholder the user marks as a group chat (people.sqlite) is never a person. Synthetic exports only.

private func q(_ db: Database, _ sql: String) throws -> Int64 { try db.scalarInt(sql) }
private func qs(_ db: Database, _ sql: String) throws -> String? { try db.scalarString(sql) }
private let fb = "your_facebook_activity"

/// A Facebook page with extra label-only lines (the Participants line, "Group Invite Link: Off") before the messages.
private func page(title: String, labels: [String], _ msgs: [MetaFixtures.Msg]) -> String {
    let p = MetaFixtures.fbPage(title: title, msgs)
    let blocks = labels.map { "<div class=\"_a6-g\"><div class=\"_2ph_ _a6-h\">\($0)</div></div>" }.joined()
    return p.replacingOccurrences(of: "role=\"main\">", with: "role=\"main\">" + blocks)
}

/// Three anonymous voices' worth of lines: the labelled "Facebook user", a line with no name at all, and the owner.
private func anonymousGroupLines() -> [MetaFixtures.Msg] {
    [.init(sender: "Facebook user", text: "who brings the snacks", time: "Mar 14, 2009 7:10:00 pm"),
     .init(sender: nil, text: "not me", time: "Mar 14, 2009 7:11:00 pm"),
     .init(sender: "Test Me", text: "fine, me", time: "Mar 14, 2009 7:12:00 pm"),
     .init(sender: nil, text: "A contact added participants.", time: "Mar 14, 2009 7:09:00 pm")]
}

@Suite struct GroupChatImportTests {
    func export() -> URL { Fixtures.tempDir("fbgrp") }

    @Test func anAnonymousGroupIsStoredAsAGroupWithTwoPlaceholderVoices() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let ex = export(); defer { try? FileManager.default.removeItem(at: ex) }
        MetaFixtures.writeThread(root: ex, activity: fb, folder: "facebookuserandfacebookuser_9301", pages: [
            page(title: "Facebook user and Facebook user", labels: ["Participants: Facebook user, Test Me and Facebook user", "Group Invite Link: Off"], anonymousGroupLines())])
        let r = try MetaImporter.importExport(at: ex, service: .messenger, into: t.db, root: t.root)
        #expect(r.stats.groupsByExport == 1 && r.stats.noNameLines == 1 && r.stats.unattributed == 1)   // the system line stays without a sender
        #expect(try q(t.db, "SELECT count(*) FROM thread WHERE is_group = 1") == 1)
        #expect(try qs(t.db, "SELECT title FROM thread") == nil)                       // "Facebook user and Facebook user" names nobody
        #expect(try qs(t.db, "SELECT key FROM thread") == "fb:facebook user#9301|fb:no name#9301|9301")
        #expect(try q(t.db, "SELECT count(*) FROM thread_member") == 2)
        let nn = try q(t.db, "SELECT id FROM handle WHERE normalized = 'fb:no name#9301'")
        #expect(try qs(t.db, "SELECT sender_handle_id FROM message WHERE body = 'not me'") == String(nn))
        #expect(try qs(t.db, "SELECT name FROM contact_name WHERE handle_id = \(nn)") == "No name")
        // neither voice is a person
        let idx = try PeopleStore.index(db: t.db, overrides: OverrideSet())
        #expect(idx.persons.isEmpty)
        // the same folder again, with a later message: no second thread, the old rows are duplicates
        let ex2 = export(); defer { try? FileManager.default.removeItem(at: ex2) }
        MetaFixtures.writeThread(root: ex2, activity: fb, folder: "facebookuserandfacebookuser_9301", pages: [
            page(title: "Facebook user and Facebook user", labels: ["Participants: Facebook user, Test Me and Facebook user", "Group Invite Link: Off"],
                 [.init(sender: nil, text: "one more", time: "Mar 15, 2009 9:00:00 am")] + anonymousGroupLines())])
        let r2 = try MetaImporter.importExport(at: ex2, service: .messenger, into: t.db, root: t.root)
        #expect(r2.stats.inserted == 1 && r2.stats.duplicates == 4)
        #expect(try q(t.db, "SELECT count(*) FROM thread") == 1)
    }

    @Test func aGroupInviteLinkOrMembershipLineMakesAGroupButNotAMarketplaceChat() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let ex = export(); defer { try? FileManager.default.removeItem(at: ex) }
        // only an invite link, no Participants line
        MetaFixtures.writeThread(root: ex, activity: fb, folder: "facebookuser_9311", pages: [
            page(title: "Facebook user", labels: ["Group Invite Link: Off"], [.init(sender: "Facebook user", text: "hi all", time: "Jun 03, 2009 8:00:00 am")])])
        // only a line about the group's membership
        MetaFixtures.writeThread(root: ex, activity: fb, folder: "facebookuser_9312", pages: [
            MetaFixtures.fbPage(title: "Facebook user", [.init(sender: "Facebook user", text: "Facebook user left the group.", time: "Jul 03, 2009 8:00:00 am"),
                                                         .init(sender: "Test Me", text: "bye", time: "Jul 03, 2009 8:01:00 am")])])
        // a Marketplace conversation: Facebook prints an invite link and "named the group", but it is one person
        MetaFixtures.writeThread(root: ex, activity: fb, folder: "sellerexamplelamp_9313", pages: [
            page(title: "Seller Example \u{00B7} Lamp", labels: ["Group Invite Link: Off"], [
                .init(sender: "Seller Example", text: "A contact named the group Seller Example \u{00B7} Lamp.", time: "Aug 05, 2010 10:00:00 am"),
                .init(sender: "Seller Example", text: "is this still available?", time: "Aug 05, 2010 10:00:05 am")])])
        // a plain one-to-one chat with a deactivated account
        MetaFixtures.writeThread(root: ex, activity: fb, folder: "facebookuser_9314", pages: [
            page(title: "Facebook user", labels: ["Participants: Facebook user and Test Me"], [.init(sender: "Facebook user", text: "hey", time: "Sep 03, 2009 8:00:00 am")])])
        _ = try MetaImporter.importExport(at: ex, service: .messenger, into: t.db, root: t.root)
        func isGroup(_ ext: String) throws -> Int64 { try q(t.db, "SELECT is_group FROM thread WHERE external_id = '\(ext)'") }
        #expect(try isGroup("9311") == 1 && isGroup("9312") == 1)
        #expect(try isGroup("9313") == 0 && isGroup("9314") == 0)
        let idx = try PeopleStore.index(db: t.db, overrides: OverrideSet())
        #expect(Set(idx.persons.values.flatMap { $0.handles.map(\.normalized) }) == ["fb:seller example", "fb:facebook user#9314"])
    }

    @Test func aThreadStoredAsOneToOneIsFoundByItsFolderIdWhenTheExportSaysGroup() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let ex = export(); defer { try? FileManager.default.removeItem(at: ex) }
        MetaFixtures.writeThread(root: ex, activity: fb, folder: "facebookuser_9321", pages: [
            MetaFixtures.fbPage(title: "Facebook user", [.init(sender: "Facebook user", text: "one", time: "Jul 02, 2007 8:00:00 am")])])
        _ = try MetaImporter.importExport(at: ex, service: .messenger, into: t.db, root: t.root)
        #expect(try q(t.db, "SELECT is_group FROM thread") == 0)
        let ex2 = export(); defer { try? FileManager.default.removeItem(at: ex2) }
        MetaFixtures.writeThread(root: ex2, activity: fb, folder: "facebookuser_9321", pages: [
            page(title: "Facebook user", labels: ["Participants: Facebook user, Test Me and Facebook user"], [
                .init(sender: "Facebook user", text: "one", time: "Jul 02, 2007 8:00:00 am"), .init(sender: "Facebook user", text: "two", time: "Jul 02, 2007 8:05:00 am")])])
        let r = try MetaImporter.importExport(at: ex2, service: .messenger, into: t.db, root: t.root)
        #expect(r.stats.duplicates == 1 && r.stats.inserted == 1)
        #expect(try q(t.db, "SELECT count(*) FROM thread") == 1)
        #expect(try q(t.db, "SELECT is_group FROM thread") == 1)
    }

    @Test func placeholderTitlesAreNotGroupNames() {
        #expect(MetaImporter.isPlaceholderTitle("Facebook user and Facebook user"))
        #expect(MetaImporter.isPlaceholderTitle("Facebook user, Facebook user and Facebook user"))
        #expect(!MetaImporter.isPlaceholderTitle("Book Club"))
        #expect(!MetaImporter.isPlaceholderTitle("Alice Example and Facebook user"))
        #expect(MetaImporter.isMarketplace(title: "Seller \u{00B7} Lamp"))
    }
}

@Suite struct MetaGroupConversionTests {
    func export() -> URL { Fixtures.tempDir("fbconv") }

    /// Puts a thread back in the shape an earlier importer left it in: one-to-one, untitled, no-name lines without a sender.
    func oldShape(_ db: Database, ext: String) throws {
        let tid = try q(db, "SELECT id FROM thread WHERE external_id = '\(ext)'")
        let nn = try q(db, "SELECT coalesce((SELECT id FROM handle WHERE normalized = 'fb:no name#\(ext)'), -1)")
        try db.exec("UPDATE message SET sender_handle_id = NULL WHERE sender_handle_id = \(nn)")
        try db.exec("DELETE FROM thread_member WHERE handle_id = \(nn)")
        try db.exec("UPDATE thread SET is_group = 0, title = NULL, key = 'fb:facebook user#\(ext)' WHERE id = \(tid)")
    }

    @Test func oldAnonymousGroupsBecomeGroupsAndTheirNoNameLinesGetAPlaceholder() throws {
        // (the "No name" handle row is left behind by oldShape, so apply finds it rather than creating it)
        let t = try TestArchive(); defer { t.cleanup() }
        let ex = export(); defer { try? FileManager.default.removeItem(at: ex) }
        MetaFixtures.writeThread(root: ex, activity: fb, folder: "bookclub_9401", pages: [
            page(title: "Book Club", labels: ["Participants: Facebook user, Test Me and Facebook user", "Group Invite Link: Off"], anonymousGroupLines())])
        MetaFixtures.writeThread(root: ex, activity: fb, folder: "facebookuser_9402", pages: [
            page(title: "Facebook user", labels: ["Participants: Facebook user and Test Me"], [.init(sender: "Facebook user", text: "hey", time: "Sep 03, 2009 8:00:00 am")])])
        _ = try MetaImporter.importExport(at: ex, service: .messenger, into: t.db, root: t.root)
        try oldShape(t.db, ext: "9401")
        let before = try q(t.db, "SELECT count(*) FROM message WHERE canonical_id IS NULL")
        #expect(try q(t.db, "SELECT count(*) FROM message WHERE sender_handle_id IS NULL AND is_from_me = 0") == 2)
        // as an old archive, the group's handle is a person
        #expect(try PeopleStore.index(db: t.db, overrides: OverrideSet()).persons.count == 2)

        let shapes = try MetaGroupConversion.scan(exportRoot: ex, service: .messenger)
        let plan = try MetaGroupConversion.plan(shapes: shapes, db: t.db)
        #expect(plan.threads.count == 1)
        let p = try #require(plan.threads.first)
        #expect(!p.wasGroup && p.becomesGroup && p.reason == "participants" && p.newTitle == "Book Club" && p.noNameRows == 1)
        let r = try MetaGroupConversion.apply(plan, db: t.db)
        #expect(r.flipped == 1 && r.titled == 1 && r.noNameRows == 1 && r.noNameThreads == 1 && r.rekeyed == 1)
        #expect(try q(t.db, "SELECT is_group FROM thread WHERE external_id = '9401'") == 1)
        #expect(try qs(t.db, "SELECT title FROM thread WHERE external_id = '9401'") == "Book Club")
        #expect(try qs(t.db, "SELECT key FROM thread WHERE external_id = '9401'") == "fb:facebook user#9401|fb:no name#9401|9401")
        #expect(try q(t.db, "SELECT count(*) FROM message WHERE sender_handle_id IS NULL AND is_from_me = 0") == 1)     // the system line
        #expect(try q(t.db, "SELECT count(*) FROM message WHERE canonical_id IS NULL") == before)
        #expect(try PeopleStore.index(db: t.db, overrides: OverrideSet()).persons.count == 1)
        // nothing left to do, and a later export of the folder adds only its new line, in the same thread
        #expect(try MetaGroupConversion.plan(shapes: shapes, db: t.db).threads.isEmpty)
        let ex2 = export(); defer { try? FileManager.default.removeItem(at: ex2) }
        MetaFixtures.writeThread(root: ex2, activity: fb, folder: "bookclub_9401", pages: [
            page(title: "Book Club", labels: ["Participants: Facebook user, Test Me and Facebook user", "Group Invite Link: Off"],
                 [.init(sender: nil, text: "later", time: "Mar 16, 2009 8:00:00 am")] + anonymousGroupLines())])
        let ri = try MetaImporter.importExport(at: ex2, service: .messenger, into: t.db, root: t.root)
        #expect(ri.stats.inserted == 1 && ri.stats.duplicates == 4)
        #expect(try q(t.db, "SELECT count(*) FROM thread") == 2)
    }

    @Test func aSecondOneToOneCopyOfAGroupIsFoldedIntoIt() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let ex1 = export(); defer { try? FileManager.default.removeItem(at: ex1) }
        MetaFixtures.writeThread(root: ex1, activity: fb, folder: "robin_9501", pages: [
            MetaFixtures.fbPage(title: "Robin", labelOnly: "Participants: Robin Example, Facebook user and Test Me", [
                .init(sender: "Robin Example", text: "hello there", time: "Oct 02, 2009 8:00:00 am"), .init(sender: "Test Me", text: "hi", time: "Oct 02, 2009 8:01:00 am")])])
        _ = try MetaImporter.importExport(at: ex1, service: .messenger, into: t.db, root: t.root)
        let first = try q(t.db, "SELECT id FROM thread")
        // an earlier importer made a one-to-one copy from a later export where Robin had gone anonymous too (it knew the folder
        // neither by the thread's id nor by the folder's source row, which today's importer reads)
        try t.db.exec("UPDATE thread SET external_id = 'elsewhere' WHERE id = \(first)")
        try t.db.exec("UPDATE source SET path = 'elsewhere' WHERE kind = 'messenger-thread'")
        let ex2 = export(); defer { try? FileManager.default.removeItem(at: ex2) }
        MetaFixtures.writeThread(root: ex2, activity: fb, folder: "robin_9501", pages: [
            MetaFixtures.fbPage(title: "Robin", [
                .init(sender: "Facebook user", text: "hello there", time: "Oct 02, 2009 8:00:00 am"), .init(sender: "Test Me", text: "hi", time: "Oct 02, 2009 8:01:00 am"),
                .init(sender: "Facebook user", text: "see you", time: "Nov 02, 2009 8:00:00 am")])])
        _ = try MetaImporter.importExport(at: ex2, service: .messenger, into: t.db, root: t.root)
        try t.db.exec("UPDATE thread SET external_id = '9501' WHERE id = \(first)")
        #expect(try q(t.db, "SELECT count(*) FROM thread") == 2)
        #expect(try q(t.db, "SELECT count(*) FROM message WHERE canonical_id IS NULL") == 5)

        let shapes = try MetaGroupConversion.scan(exportRoot: ex2, service: .messenger) + MetaGroupConversion.scan(exportRoot: ex1, service: .messenger)
        let plan = try MetaGroupConversion.plan(shapes: shapes, db: t.db)
        #expect(plan.threads.count == 1 && plan.threads[0].mergeInto == first)
        let r = try MetaGroupConversion.apply(plan, db: t.db)
        #expect(r.merged == 1 && r.rowsMoved == 3 && r.rowsLinked == 2)
        #expect(try q(t.db, "SELECT count(*) FROM thread") == 1)
        #expect(try q(t.db, "SELECT count(*) FROM message WHERE canonical_id IS NULL") == 3)
        #expect(try q(t.db, "SELECT count(*) FROM message") == 5)
        #expect(try q(t.db, "SELECT count(*) FROM thread_member") == 2)
        #expect(try PeopleStore.index(db: t.db, overrides: OverrideSet()).persons.isEmpty)
    }
}

@Suite struct HandSetGroupChatTests {
    /// A one-to-one-looking thread with a per-thread placeholder (lines labelled and unlabelled), and a real person's chat.
    func archive() throws -> TestArchive {
        let t = try TestArchive()
        let ex = Fixtures.tempDir("fbhand"); defer { try? FileManager.default.removeItem(at: ex) }
        MetaFixtures.writeThread(root: ex, activity: fb, folder: "facebookuser_9601", pages: [
            MetaFixtures.fbPage(title: "Facebook user", [.init(sender: "Facebook user", text: "who has the key?", time: "Feb 06, 2010 8:00:00 am"),
                                                         .init(sender: nil, text: "under the mat", time: "Feb 06, 2010 8:01:00 am"),
                                                         .init(sender: "Test Me", text: "great", time: "Feb 06, 2010 8:02:00 am")])])
        MetaFixtures.writeThread(root: ex, activity: fb, folder: "aliceexample_9602", pages: [
            MetaFixtures.fbPage(title: "Alice Example", [.init(sender: "Alice Example", text: "hello", time: "Mar 06, 2010 8:00:00 am")])])
        _ = try MetaImporter.importExport(at: ex, service: .messenger, into: t.db, root: t.root)
        return t
    }

    @Test func aHandSetGroupIsNeverAPersonAndShowsItsMembersAndVoices() throws {
        let t = try archive(); defer { t.cleanup() }
        #expect(try q(t.db, "SELECT is_group FROM thread WHERE external_id = '9601'") == 0)       // nothing in the export says group
        let anon = "fb:facebook user#9601"
        let alice = try #require(try PeopleStore.index(db: t.db, overrides: OverrideSet()).person(normalized: "fb:alice example"))
        let ov = try PeopleOverrides(root: t.root)
        let before = try ov.setGroup(anon, title: nil, members: [.init(handle: "fb:alice example", name: "Alice"), .init(handle: nil, name: "Casey")])
        #expect(before == nil)
        let o = PeopleOverrides.read(root: t.root)
        #expect(o.groups[anon]?.members.map(\.name) == ["Alice", "Casey"])

        let idx = try PeopleStore.index(db: t.db, overrides: o)
        #expect(idx.person(normalized: anon) == nil && idx.persons.count == 1)
        let reader = try ArchiveReader(root: t.root)
        let convs = GroupChats.apply(try reader.conversations(), overrides: o)
        let c = try #require(convs.first { $0.handGroup != nil })
        #expect(c.isGroup && c.title(memberName: { _ in "?" }) == "Alice, Casey")
        let roll = PeopleList.roll(conversations: try reader.conversations(), index: idx, includeHidden: false)
        #expect(roll.groups.map(\.id) == [c.id] && roll.people.count == 1 && roll.orphans.isEmpty)

        let web = try WebService(root: t.root)
        let th = try web.thread(c.id)
        #expect(th.isGroup && th.byHand == true && th.members == ["Alice Example", "Casey"] && th.title == "Alice, Casey")
        let msgs = try web.latest(scope: MessageScope(thread: c.id), limit: 10).messages
        #expect(msgs.map { $0.sender } == [GroupChats.memberA, GroupChats.memberB, nil])
        let people = try web.people()
        #expect(people.people.map(\.id) == [alice.id] && people.groups.first?.byHand == true && people.groups.first?.members == 2)
        let detail = try web.person(alice.id)
        #expect(detail.groups.map(\.id) == [c.id] && detail.groups.first?.byHand == true)

        // a title by hand wins over the members; undo puts the person back
        try ov.setGroup(anon, title: "Chess club", members: [])
        #expect(try WebService(root: t.root).thread(c.id).title == "Chess club")
        try ov.restoreGroup(anon, nil)
        #expect(try PeopleStore.index(db: t.db, overrides: PeopleOverrides.read(root: t.root)).person(normalized: anon) != nil)
    }

    @Test func voicesAndNoNameHandles() {
        let g = HandGroup(handle: "fb:facebook user#77", title: nil, members: [])
        #expect(GroupChats.noNameHandle(forGroupHandle: "fb:facebook user#77") == "fb:no name#77")
        #expect(GroupChats.noNameHandle(forGroupHandle: "ig:instagram user#77") == "ig:no name#77")
        #expect(GroupChats.noNameHandle(forGroupHandle: "fb:alice") == nil)
        #expect(GroupChats.voice(senderNormalized: "fb:facebook user#77", isFromMe: false, in: g) == "Member A")
        #expect(GroupChats.voice(senderNormalized: "fb:no name#77", isFromMe: false, in: g) == "Member B")
        #expect(GroupChats.voice(senderNormalized: nil, isFromMe: false, in: g) == "Member B")
        #expect(GroupChats.voice(senderNormalized: nil, isFromMe: true, in: g) == nil)
        #expect(GroupChats.voice(senderNormalized: "fb:alice", isFromMe: false, in: g) == nil)
        #expect(GroupChats.membersLine(["A", "B", "C"]) == "Members (by hand): A, B and C")
        #expect(GroupChats.membersLine([]) == nil)
    }

    @Test func aVersionOnePeopleFileGainsTheGroupTables() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let url = PeopleOverrides.fileURL(root: t.root)
        let db = try Database(path: url.path)
        try PeopleOverrides.createSchema(db)
        try db.exec("CREATE TABLE reject (a TEXT NOT NULL, b TEXT NOT NULL, at INTEGER NOT NULL, PRIMARY KEY (a, b)) WITHOUT ROWID")
        try db.exec("INSERT INTO rename(handle, name, at) VALUES ('+15550100', 'Pat', 1)")
        try db.setUserVersion(1)
        #expect(PeopleOverrides.read(root: t.root).groups.isEmpty)          // an older file reads as no groups
        let ov = try PeopleOverrides(root: t.root)
        #expect(try db.userVersion() == 2 && db.tableExists("group_chat") && db.tableExists("group_member"))
        #expect(try ov.read().renames["+15550100"]?.name == "Pat")
    }
}
