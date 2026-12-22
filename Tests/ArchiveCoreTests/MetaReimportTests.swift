import Testing
import Foundation
@testable import ArchiveCore

// A newer Meta export of an account whose older export is already in the archive: a date limit (`--since`), folders matched to the
// threads an earlier import put them in (accounts renamed or deactivated in between), the JSON follower lists for usernames, and
// the English like lines of group chats. Synthetic only: invented names, text, ids and times.

private func q(_ db: Database, _ sql: String) throws -> Int64 { try db.scalarInt(sql) }
private func qs(_ db: Database, _ sql: String) throws -> String? { try db.scalarString(sql) }

private let t0: Int64 = 1_605_000_000_000          // an invented instant; the other times are offsets from it
private let day: Int64 = 86_400_000

/// A one-page JSON thread folder of two people, messages given oldest first.
private func thread(_ root: URL, _ folder: String, other: String, category: String = "inbox", _ msgs: [(String, Int64, String)]) {
    MetaJSONFixtures.writeThread(root: root, category: category, folder: folder, pages: [MetaJSONFixtures.page(
        participants: [other, "Test Me"], title: other, msgs.reversed().map { MetaJSONFixtures.msg($0.0, $0.1, $0.2) })])
}

private func importIG(_ root: URL, _ t: TestArchive, since: Int64? = nil, allowOtherRange: Bool = false) throws -> MetaImportReport {
    var o = MetaImportOptions(me: "Test Me")
    o.sinceMs = since
    o.allowOtherRange = allowOtherRange
    return try MetaImporter.importExport(at: root, service: .instagram, into: t.db, root: t.root, options: o)
}

@Suite struct MetaSinceTests {
    @Test func sinceLeavesOutOlderMessagesCountsThemAndIsAnImportOfItsOwn() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let ex = Fixtures.tempDir("igsince"); defer { try? FileManager.default.removeItem(at: ex) }
        thread(ex, "alice_11", other: "Alice Ex", [("Alice Ex", t0, "old one"), ("Test Me", t0 + 1000, "old reply"),
                                                     ("Alice Ex", t0 + 10 * day, "new one")])
        thread(ex, "bob_12", other: "Bob Ex", [("Bob Ex", t0 + 2000, "only old")])
        let r = try importIG(ex, t, since: t0 + day)
        #expect(r.stats.inserted == 1 && r.stats.outsideRange == 3 && r.stats.emptySkipped == 0)
        #expect(try q(t.db, "SELECT count(*) FROM message") == 1)
        #expect(try qs(t.db, "SELECT body FROM message") == "new one")
        // a thread with nothing in range is never opened, and its person gets no handle or name
        #expect(try q(t.db, "SELECT count(*) FROM thread") == 1)
        #expect(try q(t.db, "SELECT count(*) FROM handle WHERE normalized = 'ig:bob ex'") == 0)
        #expect(try q(t.db, "SELECT count(*) FROM contact_name") == 1)
        // the same limit again is the same import
        #expect(try importIG(ex, t, since: t0 + day).status == .alreadyImported)
        // without the limit, or with another, it would read every folder again: refused, and nothing is written
        #expect(throws: ArchiveError.self) { try importIG(ex, t) }
        #expect(throws: ArchiveError.self) { try importIG(ex, t, since: t0 + 2 * day) }
        #expect(try q(t.db, "SELECT count(*) FROM message") == 1)
        // asked for, it is another import of the folders: the older messages come in, the newer one is linked
        let all = try importIG(ex, t, allowOtherRange: true)
        #expect(all.status == .imported && all.stats.inserted == 3 && all.stats.duplicates == 1 && all.stats.outsideRange == 0)
        #expect(try ArchiveVerifier.run(db: t.db, root: t.root).passed)
    }

    @Test func untilLeavesOutLaterMessages() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let ex = Fixtures.tempDir("iguntil"); defer { try? FileManager.default.removeItem(at: ex) }
        thread(ex, "alice_11", other: "Alice Ex", [("Alice Ex", t0, "before"), ("Alice Ex", t0 + day, "at the limit")])
        var o = MetaImportOptions(me: "Test Me")
        o.untilMs = t0 + day
        let r = try MetaImporter.importExport(at: ex, service: .instagram, into: t.db, root: t.root, options: o)
        #expect(r.stats.inserted == 1 && r.stats.outsideRange == 1)
        #expect(try qs(t.db, "SELECT body FROM message") == "before")
    }

    @Test func anExportImportedWholeCanStillBeImportedWhole() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let ex = Fixtures.tempDir("igwhole"); defer { try? FileManager.default.removeItem(at: ex) }
        thread(ex, "alice_11", other: "Alice Ex", [("Alice Ex", t0, "one")])
        _ = try importIG(ex, t)
        #expect(try importIG(ex, t).status == .alreadyImported)
        // a whole import records nothing, so a later limited one of the same export is not refused
        #expect(try importIG(ex, t, since: t0 + day).status == .imported)
        // and the whole import, done already, is still recognised as done rather than refused
        #expect(try importIG(ex, t).status == .alreadyImported)
    }
}

@Suite struct MetaFolderThreadTests {
    /// The older export: two accounts with their own folders, and one person whose chat sits in two folders (one thread).
    func older(_ t: TestArchive) throws {
        let ex = Fixtures.tempDir("igold"); defer { try? FileManager.default.removeItem(at: ex) }
        thread(ex, "jo_21", other: "Jo", [("Jo", t0, "from the first jo")])
        thread(ex, "wrenhollow_22", other: "Wren Hollow", [("Wren Hollow", t0 + 1000, "from the second account")])
        thread(ex, "pax_23", other: "Pax Ex", [("Pax Ex", t0 + 2000, "first folder")])
        thread(ex, "pax_24", other: "Pax Ex", [("Pax Ex", t0 + 3000, "second folder")])
        _ = try importIG(ex, t)
        #expect(try q(t.db, "SELECT count(*) FROM thread") == 3)
    }

    func threadOf(_ t: TestArchive, _ body: String) throws -> Int64 { try q(t.db, "SELECT thread_id FROM message WHERE body = '\(body)'") }

    @Test func aRenamedAccountStaysInItsOwnThreadEvenWhenItsNewNameIsAnotherAccounts() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        try older(t)
        let ex = Fixtures.tempDir("ignew"); defer { try? FileManager.default.removeItem(at: ex) }
        // the second account is now called "Jo" too
        thread(ex, "jo_22", other: "Jo", [("Jo", t0 + 1000, "from the second account"), ("Jo", t0 + day, "renamed and still here")])
        thread(ex, "jo_21", other: "Jo", [("Jo", t0, "from the first jo"), ("Jo", t0 + day + 1, "the first jo again")])
        let r = try importIG(ex, t)
        #expect(r.stats.inserted == 2 && r.stats.duplicates == 2)
        #expect(try threadOf(t, "renamed and still here") == threadOf(t, "from the second account"))
        #expect(try threadOf(t, "the first jo again") == threadOf(t, "from the first jo"))
        #expect(try threadOf(t, "renamed and still here") != threadOf(t, "from the first jo"))
        #expect(try q(t.db, "SELECT count(*) FROM thread") == 3)
        // the new name joins the old thread as a member; the old name stays
        let second = try threadOf(t, "from the second account")
        #expect(try q(t.db, "SELECT count(*) FROM thread_member tm JOIN handle h ON h.id = tm.handle_id WHERE tm.thread_id = \(second) AND h.normalized IN ('ig:jo', 'ig:wren hollow')") == 2)
    }

    @Test func aDeactivatedAccountsSecondFolderStaysInTheThreadItWasMergedInto() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        try older(t)
        let ex = Fixtures.tempDir("ignew"); defer { try? FileManager.default.removeItem(at: ex) }
        // the thread's external id is the first folder's; the second folder is found by the earlier import's source rows
        thread(ex, "instagramuser_24", other: "Instagram User", [("Instagram User", t0 + 3000, "second folder"), ("Instagram User", t0 + day, "gone quiet")])
        let r = try importIG(ex, t)
        #expect(r.stats.inserted == 1 && r.stats.duplicates == 1)
        #expect(try threadOf(t, "gone quiet") == threadOf(t, "first folder"))
        #expect(try q(t.db, "SELECT count(*) FROM thread") == 3)
        #expect(try ArchiveVerifier.run(db: t.db, root: t.root).passed)
    }

    @Test func aNewFolderStillFindsItsThreadByThePeopleInIt() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        try older(t)
        let ex = Fixtures.tempDir("ignew"); defer { try? FileManager.default.removeItem(at: ex) }
        thread(ex, "pax_25", other: "Pax Ex", [("Pax Ex", t0 + day, "a third folder")])
        _ = try importIG(ex, t)
        #expect(try threadOf(t, "a third folder") == threadOf(t, "first folder"))
    }

    @Test func aSeparateAccountsFoldersNeverMapToTheOwnersThreads() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        try older(t)
        let ex = Fixtures.tempDir("igacct"); defer { try? FileManager.default.removeItem(at: ex) }
        // the account's chat with Jo has the folder id of the owner's own chat with Jo (a shared conversation)
        MetaJSONFixtures.writeThread(root: ex, folder: "jo_21", pages: [MetaJSONFixtures.page(participants: ["Jo", "Acct Name"], title: "Jo", [
            MetaJSONFixtures.msg("Jo", t0 + day, "to the account"),
        ])])
        MetaJSONFixtures.writeThread(root: ex, folder: "bob_31", pages: [MetaJSONFixtures.page(participants: ["Bob Ex", "Acct Name"], title: "Bob Ex", [
            MetaJSONFixtures.msg("Bob Ex", t0 + day, "hi account"),
        ])])
        var o = MetaImportOptions(me: "Test Me")
        o.separateAccount = "acct_name"
        _ = try MetaImporter.importExport(at: ex, service: .instagram, into: t.db, root: t.root, options: o)
        #expect(try threadOf(t, "to the account") != threadOf(t, "from the first jo"))
        #expect(try qs(t.db, "SELECT external_id FROM thread WHERE id = (SELECT thread_id FROM message WHERE body = 'to the account')") == "acct_name/21")
    }

    @Test func theMapPrefersTheThreadMostOfAFoldersMessagesWentInto() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        try older(t)
        let m = try MetaImporter.priorFolderThreads(db: t.db, service: .instagram, separateAccount: nil)
        let pax = try q(t.db, "SELECT thread_id FROM message WHERE body = 'first folder'")
        #expect(m["23"] == pax && m["24"] == pax)
        #expect(m["21"] != m["22"] && m.count == 4)
        #expect(try MetaImporter.priorFolderThreads(db: t.db, service: .instagram, separateAccount: "acct_name").isEmpty)
        #expect(try MetaImporter.priorFolderThreads(db: t.db, service: .messenger, separateAccount: nil).isEmpty)
    }
}

@Suite struct InstagramJSONUsernameTests {
    /// A JSON export's follower lists and profile, and one thread per name.
    func export(_ names: [String], lists: Bool = true) -> URL {
        let ex = Fixtures.tempDir("igjsonu")
        let d = ex.appendingPathComponent("connections/followers_and_following")
        try! FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        if lists {
            let followers: [[String: Any]] = [["title": "", "media_list_data": [Any](), "string_list_data": [["href": "https://www.instagram.com/dana.ford", "value": "dana.ford", "timestamp": 1]]]]
            let following: [String: Any] = ["relationships_following": [["title": "eli.park", "string_list_data": [["href": "https://www.instagram.com/_u/eli.park", "timestamp": 1]]]]]
            let close: [[String: Any]] = [["timestamp": 1, "media": [Any](), "label_values": [["label": "URL", "value": ""], ["label": "Name", "value": "Kit Moon"], ["label": "Username", "value": "kitmoon"]]]]
            try! JSONSerialization.data(withJSONObject: followers).write(to: d.appendingPathComponent("followers_1.json"))
            try! JSONSerialization.data(withJSONObject: following).write(to: d.appendingPathComponent("following.json"))
            try! JSONSerialization.data(withJSONObject: close).write(to: d.appendingPathComponent("close_friends.json"))
        }
        let p = ex.appendingPathComponent("personal_information/personal_information")
        try! FileManager.default.createDirectory(at: p, withIntermediateDirectories: true)
        let profile: [String: Any] = ["profile_user": [["title": "User Information", "string_map_data": ["Username": ["href": "", "value": "testme", "timestamp": 0], "Name": ["href": "", "value": "Test Me", "timestamp": 0]]]]]
        try! JSONSerialization.data(withJSONObject: profile).write(to: p.appendingPathComponent("personal_information.json"))
        for (i, n) in names.enumerated() { thread(ex, InstagramUsernames.normalize(n) + "_\(40 + i)", other: n, [(n, t0 + Int64(i) * 1000, "hello")]) }
        return ex
    }

    @Test func theJSONListsAndProfileAreRead() throws {
        let ex = export([]); defer { try? FileManager.default.removeItem(at: ex) }
        #expect(InstagramUsernames.loadPool(exportRoot: ex).usernames == ["dana.ford", "eli.park", "kitmoon"])
        #expect(InstagramUsernames.selfUsername(exportRoot: ex) == "testme")
        #expect(InstagramUsernames.jsonListUsernames(["label": "Username", "value": "not a username!"]).isEmpty)
    }

    @Test func aHandleTheNewExportDoesNotNameKeepsItsUsername() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let ex = export(["Dana Ford", "Kit Moon"]); defer { try? FileManager.default.removeItem(at: ex) }
        let r = try importIG(ex, t)
        let u = try #require(r.usernames)
        #expect(u.poolUsernames == 3 && u.selfUsername && u.high == 2 && u.written && u.keptFromEarlier == 0)
        // an earlier export's username for someone this export no longer has a chat with
        try t.db.exec("INSERT INTO handle(raw, normalized, kind) VALUES ('Gone Ex', 'ig:gone ex', 'instagram-user')")
        try t.db.exec("INSERT INTO handle_username(handle_id, username, confidence, method) SELECT id, 'gone.ex', 'high', 'title-exact' FROM handle WHERE normalized = 'ig:gone ex'")
        let again = try InstagramUsernames.apply(exportRoot: ex, into: t.db)
        #expect(again.keptFromEarlier == 1 && again.high == 2)
        #expect(try q(t.db, "SELECT count(*) FROM handle_username") == 3)
        #expect(try qs(t.db, "SELECT username FROM handle_username u JOIN handle h ON h.id = u.handle_id WHERE h.normalized = 'ig:gone ex'") == "gone.ex")
        // a handle the export names but can no longer resolve (left the lists) keeps its earlier username too
        thread(ex, "quietperson_49", other: "Quiet Person", [("Quiet Person", t0 + 9000, "hello")])
        try t.db.exec("INSERT INTO handle(raw, normalized, kind) VALUES ('Quiet Person', 'ig:quiet person', 'instagram-user')")
        try t.db.exec("INSERT INTO handle_username(handle_id, username, confidence, method) SELECT id, 'quiet.person', 'high', 'title-exact' FROM handle WHERE normalized = 'ig:quiet person'")
        let third = try InstagramUsernames.apply(exportRoot: ex, into: t.db)
        #expect(third.keptFromEarlier == 2 && third.none == 2)
        #expect(try qs(t.db, "SELECT username FROM handle_username u JOIN handle h ON h.id = u.handle_id WHERE h.normalized = 'ig:quiet person'") == "quiet.person")
    }

    @Test func aUsernameNowHighOnTheCurrentNameIsMadeLowOnTheEarlierOne() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let ex = export(["Dana Ford"]); defer { try? FileManager.default.removeItem(at: ex) }
        // an earlier export called the same account "Dana F" and resolved it high
        try t.db.exec("INSERT INTO handle(raw, normalized, kind) VALUES ('Dana F', 'ig:dana f', 'instagram-user')")
        try t.db.exec("INSERT INTO handle_username(handle_id, username, confidence, method) SELECT id, 'dana.ford', 'high', 'story' FROM handle WHERE normalized = 'ig:dana f'")
        let r = try #require(try importIG(ex, t).usernames)
        #expect(r.olderHighDemoted == 1 && r.keptFromEarlier == 1)
        #expect(try q(t.db, "SELECT count(*) FROM handle_username WHERE username = 'dana.ford' AND confidence = 'high'") == 1)
        #expect(try qs(t.db, "SELECT confidence || ' ' || method FROM handle_username u JOIN handle h ON h.id = u.handle_id WHERE h.normalized = 'ig:dana f'") == "low story+renamed")
        #expect(try qs(t.db, "SELECT h.normalized FROM handle_username u JOIN handle h ON h.id = u.handle_id WHERE u.confidence = 'high'") == "ig:dana ford")
    }

    @Test func anExportWithNoListsReplacesNoUsername() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let ex = export(["Dana Ford"], lists: false); defer { try? FileManager.default.removeItem(at: ex) }
        _ = try importIG(ex, t)
        try t.db.exec("INSERT INTO handle_username(handle_id, username, confidence, method) SELECT id, 'dana.ford', 'high', 'title-exact' FROM handle WHERE normalized = 'ig:dana ford'")
        let r = try InstagramUsernames.apply(exportRoot: ex, into: t.db)
        #expect(r.refusedEmptyPool && r.poolUsernames == 0)
        #expect(try qs(t.db, "SELECT username FROM handle_username") == "dana.ford")
    }
}

@Suite struct InstagramGroupLikeLineTests {
    @Test func aGroupChatsUsernameLikeLinesBecomeTheSendersNotes() {
        #expect(InstagramSystemLines.translateEnglish("some.user liked a message", actor: "Some User", inGroup: true)
                == .init(kind: "system", note: "Some User liked a message", fallback: false))
        #expect(InstagramSystemLines.translateEnglish("some_user9 reacted \u{1F602} to a message", actor: "Some User", inGroup: true)
                == .init(kind: "system", note: "Some User reacted \u{1F602} to a message", fallback: false))
        #expect(InstagramSystemLines.translateEnglish("me.myself liked a message", actor: "Test Me", isMe: true, inGroup: true)
                == .init(kind: "system", note: "You liked a message", fallback: false))
        // a sentence is not a like line
        #expect(InstagramSystemLines.translateEnglish("everyone liked a message I sent", actor: "Some User", inGroup: true) == nil)
        #expect(InstagramSystemLines.translateEnglish("Some User liked a message", actor: "Some User", inGroup: true) == nil)
        #expect(InstagramSystemLines.translateEnglish("she liked a message", actor: "Some User", inGroup: true) == nil)
        #expect(InstagramSystemLines.translateEnglish("someone reacted \u{1F602} to a message", actor: "Some User", inGroup: true) == nil)
        // outside a group chat the line is what someone wrote
        #expect(InstagramSystemLines.translateEnglish("some.user liked a message", actor: "Some User") == nil)
    }

    @Test func theyAreStoredAsSystemLinesOnImport() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let ex = Fixtures.tempDir("iggroup"); defer { try? FileManager.default.removeItem(at: ex) }
        MetaJSONFixtures.writeThread(root: ex, folder: "group_51", pages: [MetaJSONFixtures.page(participants: ["Ann Ex", "Bo Ex", "Test Me"], title: "Crew", [
            MetaJSONFixtures.msg("Bo Ex", t0 + 2000, "bo.ex reacted \u{2764}\u{FE0F} to a message"),
            MetaJSONFixtures.msg("Ann Ex", t0 + 1000, "ann.ex liked a message"),
            MetaJSONFixtures.msg("Test Me", t0, "hi crew"),
        ])])
        _ = try importIG(ex, t)
        #expect(try q(t.db, "SELECT count(*) FROM message WHERE kind = 'system' AND body IS NULL") == 2)
        #expect(try qs(t.db, "SELECT note FROM message WHERE ts_ms = \(t0 + 1000)") == "Ann Ex liked a message")
        #expect(try qs(t.db, "SELECT note FROM message WHERE ts_ms = \(t0 + 2000)") == "Bo Ex reacted \u{2764}\u{FE0F} to a message")
    }
    @Test func aOneToOneChatKeepsSuchALineAsText() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let ex = Fixtures.tempDir("igone"); defer { try? FileManager.default.removeItem(at: ex) }
        thread(ex, "annex_52", other: "Ann Ex", [("Ann Ex", t0, "mo.friend liked a message")])
        _ = try importIG(ex, t)
        #expect(try qs(t.db, "SELECT body FROM message") == "mo.friend liked a message")
        #expect(try q(t.db, "SELECT count(*) FROM message WHERE kind = 'system'") == 0)
    }
}
