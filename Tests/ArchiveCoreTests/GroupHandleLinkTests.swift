import Testing
import Foundation
@testable import ArchiveCore

// Handles with no 1:1 conversation (a group-chat member, an address with no messages) joined to a person by a manual link, and
// the messages a person wrote in group chats. Synthetic archives only (invented names, 555-01xx and 555-03xx numbers).

private let day: Int64 = 86_400_000
private let t0 = MetaFixtures.ms("2006-02-01T00:00:00Z")

@Suite struct GroupHandleLinkTests {
    /// Wes has a 1:1 thread (5 messages) and is in a group chat with Gail, who never had a 1:1 thread (3 group lines), and Wes's
    /// email is in the address book with no messages.
    static func archive() throws -> (TestArchive, PeopleBuilder, wes: Int64, gail: (id: Int64, normalized: String), mail: (id: Int64, normalized: String)) {
        let t = try TestArchive()
        let b = PeopleBuilder(t)
        try b.phone("212-555-0301", name: "Wes Sample", count: 5)
        let w = try b.writer()
        try t.db.transaction {
            let members = ["212-555-0301", "212-555-0302"]
            for i in 0..<7 {
                let from: String? = i < 3 ? "212-555-0302" : (i < 5 ? "212-555-0301" : nil)
                try w.add(MessageRecord(participants: members, sender: from, tsMs: t0 + Int64(i) * day, isFromMe: from == nil, service: "mms", body: "group \(i)"))
            }
            try w.noteName(forRaw: "212-555-0302", name: "Gail Example")
            try w.noteName(forRaw: "wes@example.com", name: "Wes Sample", origin: ContactOrigin.iphoneAddressBook, priority: ContactPriority.iphoneAddressBook)
        }
        try PeopleStore.rematch(db: t.db)
        func handle(_ raw: String) throws -> (Int64, String) {
            let st = try t.db.prepare("SELECT id, normalized FROM handle WHERE raw = ?")
            st.bind(1, raw)
            guard try st.step() else { throw TestError("no handle \(raw)") }
            return (st.int(0), st.string(1) ?? "")
        }
        let wes = try handle("212-555-0301").0
        return (t, b, wes, try handle("212-555-0302"), try handle("wes@example.com"))
    }

    struct TestError: Error { let text: String; init(_ t: String) { text = t } }

    @Test func groupOnlyAndMessagelessHandlesAreNoPeopleOfTheirOwn() throws {
        let (t, b, wes, gail, mail) = try Self.archive(); defer { t.cleanup() }
        let idx = try b.index()
        #expect(idx.persons.count == 1 && idx.persons[wes] != nil)
        #expect(idx.person(ofHandle: gail.id) == nil && idx.person(ofHandle: mail.id) == nil)
    }

    @Test func aLinkPullsInAGroupOnlyHandleAndAMessagelessOne() throws {
        let (t, b, wes, gail, mail) = try Self.archive(); defer { t.cleanup() }
        let r = try PeopleActions.link(person: wes, handles: [gail, mail], in: try b.index(), overrides: try PeopleOverrides(root: t.root))
        #expect(r.linked == [gail.id, mail.id] && r.already.isEmpty && r.refused.isEmpty)

        let idx = try b.index(PeopleOverrides.read(root: t.root))
        let p = try #require(idx.persons[wes])
        #expect(idx.persons.count == 1)                                           // no new person
        #expect(Set(p.handles.map(\.handleID)) == [wes, gail.id, mail.id])
        #expect(p.handles.filter { $0.handleID != wes }.allSatisfy { $0.origin == "manual" && $0.threadIDs.isEmpty && $0.messages == 0 })
        #expect(p.handles.first { $0.handleID == mail.id }?.raw == "wes@example.com")
        #expect(p.messages == 5 && p.threadIDs.count == 1)                        // the 1:1 conversation is unchanged
        #expect(idx.person(ofHandle: gail.id)?.id == wes)

        // linking again changes nothing
        let again = try PeopleActions.link(person: wes, handles: [gail], in: idx, overrides: try PeopleOverrides(root: t.root))
        #expect(again.linked.isEmpty && again.already == [gail.id])

        // the web page: the group chat is listed, and Wes's 2 group lines plus Gail's 3 count as group messages, apart from the 5
        let service = try WebService(root: t.root)
        let d = try service.person(wes)
        #expect(d.messages == 5 && d.groupMessages == 5 && d.groups.count == 1 && d.groups[0].messages == 7)
        #expect(try service.people().people.first { $0.id == wes }?.groupMessages == 5)
    }

    @Test func aHandleOfAnotherPersonOrAHandSetGroupIsRefused() throws {
        let (t, b, wes, gail, _) = try Self.archive(); defer { t.cleanup() }
        try b.phone("212-555-0303", name: "Ola Other", count: 2)
        try PeopleStore.rematch(db: t.db)
        let idx = try b.index()
        let ola = try #require(idx.persons.values.first { $0.name == "Ola Other" })
        let olaHandle = (ola.id, ola.handles[0].normalized)
        let r = try PeopleActions.link(person: wes, handles: [olaHandle], in: idx, overrides: try PeopleOverrides(root: t.root))
        #expect(r.linked.isEmpty && r.refused.count == 1)
        #expect(try PeopleOverrides.read(root: t.root).links.isEmpty)             // nothing written

        var o = OverrideSet()
        o.groups[gail.normalized] = OverrideSet.GroupChat(title: nil, members: [], at: 0)
        let g = try PeopleActions.link(person: wes, handles: [gail], in: try b.index(o), overrides: try PeopleOverrides(root: t.root))
        #expect(g.linked.isEmpty && g.refused.count == 1)
    }

    /// A link between two handles that both lack a 1:1 conversation makes no person (nothing would show for it).
    @Test func linkedOnlyHandlesNeverMakeAPersonAlone() throws {
        let (t, b, _, gail, mail) = try Self.archive(); defer { t.cleanup() }
        try PeopleOverrides(root: t.root).merge([gail.normalized], with: [mail.normalized])
        let idx = try b.index(PeopleOverrides.read(root: t.root))
        #expect(idx.persons.count == 1 && idx.person(ofHandle: gail.id) == nil && idx.person(ofHandle: mail.id) == nil)
    }

    /// The address-book email was stored before the phone thread, so its handle id is lower: the link must not renumber the person
    /// (pages and review decks point at the id), and a merge returns the id the merged person really has.
    @Test func aLinkedHandleWithALowerIdKeepsThePersonsId() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let b = PeopleBuilder(t)
        let w0 = try b.writer()
        try t.db.transaction { try w0.noteName(forRaw: "ivy@example.com", name: "Ivy Sample") }
        try b.phone("212-555-0311", name: "Ivy Sample", count: 4)
        try b.meta(.messenger, name: "Ivy Elsewhere", count: 3)
        try PeopleStore.rematch(db: t.db)
        let st = try t.db.prepare("SELECT id, normalized FROM handle WHERE raw = 'ivy@example.com'")
        _ = try st.step()
        let mail = (st.int(0), st.string(1) ?? "")
        let idx = try b.index()
        let ivy = try #require(idx.persons.values.first { $0.name == "Ivy Sample" })
        #expect(mail.0 < ivy.id)
        _ = try PeopleActions.link(person: ivy.id, handles: [mail], in: idx, overrides: try PeopleOverrides(root: t.root))
        let after = try b.index(PeopleOverrides.read(root: t.root))
        #expect(after.persons[ivy.id]?.handles.count == 2 && after.persons[mail.0] == nil)

        let other = try #require(after.persons.values.first { $0.name == "Ivy Elsewhere" })
        let merged = try PeopleActions.merge([other.id, ivy.id], in: after, overrides: try PeopleOverrides(root: t.root))
        let final = try b.index(PeopleOverrides.read(root: t.root))
        #expect(merged == ivy.id && final.persons[ivy.id]?.handles.count == 3 && final.persons.count == 1)
    }

    /// Without any link, everyone's group lines count for them: retroactive, from the archive as it is.
    @Test func groupMessagesCountForEveryPersonWithoutALink() throws {
        let (t, _, wes, _, _) = try Self.archive(); defer { t.cleanup() }
        let reader = try ArchiveReader(root: t.root)
        let counts = try reader.groupMessageCountsByHandle()
        #expect(counts[wes] == 2 && counts.values.reduce(0, +) == 5)              // the owner's own 2 lines are not anyone's
        let d = try WebService(root: t.root).person(wes)
        #expect(d.messages == 5 && d.groupMessages == 2)
    }
}
