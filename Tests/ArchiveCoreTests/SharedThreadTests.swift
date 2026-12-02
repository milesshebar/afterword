import Testing
import Foundation
@testable import ArchiveCore

// Two handles of one person (a phone number and an email) that are both members of one 1:1 thread. The person's thread
// list must hold that thread once, or a timeline shows its messages twice and per-service counts double.
// Synthetic archives only (invented names, 555-01xx numbers, example.com).

private let day: Int64 = 86_400_000
private let base = MetaFixtures.ms("2006-01-01T00:00:00Z")

private struct SharedThreadFixture {
    let t: TestArchive
    let b: PeopleBuilder
    /// Thread ids: `shared` has both the phone and the email as members; `emailOnly` is the email's own thread; `messenger` is a third.
    let shared: Int64, emailOnly: Int64, messenger: Int64
    /// Every canonical message, ordered by `(ts_ms, id)`.
    let expected: [Int64]

    init() throws {
        t = try TestArchive()
        b = PeopleBuilder(t)
        try b.phone("212-555-0161", name: "Dana Sample", count: 30, start: base, step: 2 * day, tag: "a")
        try b.phone("dana.sample@example.com", name: "Dana Sample", count: 12, start: base + day, step: 3 * day, services: ["imessage"], tag: "b")
        try b.meta(.messenger, name: "Dana Sample", count: 20, start: base, step: 4 * day, tag: "c")
        let phone = try t.db.scalarInt("SELECT id FROM handle WHERE normalized = '+12125550161'")
        let email = try t.db.scalarInt("SELECT id FROM handle WHERE normalized = 'dana.sample@example.com'")
        shared = try t.db.scalarInt("SELECT thread_id FROM thread_member WHERE handle_id = \(phone)")
        emailOnly = try t.db.scalarInt("SELECT thread_id FROM thread_member WHERE handle_id = \(email)")
        messenger = try t.db.scalarInt("SELECT id FROM thread WHERE service = 'messenger'")
        // the email is also a member of the phone number's thread (one conversation reached at both addresses)
        try t.db.exec("INSERT INTO thread_member(thread_id, handle_id) VALUES (\(shared), \(email))")
        try PeopleStore.rematch(db: t.db)
        let rows = try t.db.prepare("SELECT id FROM message WHERE canonical_id IS NULL ORDER BY ts_ms, id")
        var ids: [Int64] = []
        while try rows.step() { ids.append(rows.int(0)) }
        expected = ids
    }

    func person() throws -> Person {
        let idx = try b.index()
        return try #require(idx.persons.values.first { $0.name == "Dana Sample" })
    }

    func cleanup() { t.cleanup() }
}

/// Every message of a scope, read backwards from the newest in pages of `size`.
private func readAll(_ reader: ArchiveReader, _ scope: MessageScope, size: Int) throws -> [MessageRow] {
    var window = try reader.latest(scope: scope, limit: size)
    var all = window
    while let first = window.first {
        let older = try reader.before(scope: scope, key: MessageKey(tsMs: first.tsMs, id: first.id), limit: size)
        if older.isEmpty { break }
        all = older + all; window = older
    }
    return all
}

@Suite struct SharedThreadTests {
    @Test func messageScopeHoldsEachThreadOnceSorted() {
        #expect(MessageScope(threads: [3, 1, 3, 2, 1]).threadIDs == [1, 2, 3])
        #expect(MessageScope(threads: [3, 1, 3, 2, 1], services: [.sms]).threadIDs == [1, 2, 3])
        #expect(MessageScope(threads: [3, 1, 3, 2, 1]) == MessageScope(threads: [1, 2, 3]))
        #expect(MessageScope(thread: 7).threadIDs == [7])
        #expect(MessageScope(threads: []).threadIDs.isEmpty)
    }

    @Test func personThreadIDsAreUniqueWhenTwoHandlesShareAThread() throws {
        let f = try SharedThreadFixture(); defer { f.cleanup() }
        let p = try f.person()
        #expect(p.handles.count == 3)
        #expect(p.handles.flatMap(\.threadIDs).count == 4)                       // the shared thread is listed under both handles
        #expect(p.threadIDs == [f.shared, f.emailOnly, f.messenger].sorted())
    }

    @Test func timelineShowsEachMessageOnceInOrder() throws {
        let f = try SharedThreadFixture(); defer { f.cleanup() }
        let p = try f.person()
        let reader = try ArchiveReader(root: f.t.root)
        let scope = MessageScope(threads: p.threadIDs)
        #expect(f.expected.count == 62)
        #expect(try reader.messageCount(scope: scope) == 62)
        for size in [1, 7, 25, 500] {
            #expect(try readAll(reader, scope, size: size).map(\.id) == f.expected, "page \(size)")
        }
        // forwards, and the newest and oldest pages
        var forward = try reader.after(scope: scope, key: MessageKey(tsMs: 0, id: 0), limit: 9)
        while let last = forward.last {
            let more = try reader.after(scope: scope, key: MessageKey(tsMs: last.tsMs, id: last.id), limit: 9)
            if more.isEmpty { break }
            forward += more
        }
        #expect(forward.map(\.id) == f.expected)
        #expect(try reader.latest(scope: scope, limit: 10).map(\.id) == Array(f.expected.suffix(10)))
        #expect(try reader.after(scope: scope, key: MessageKey(tsMs: 0, id: 0), limit: 10).map(\.id) == Array(f.expected.prefix(10)))
        // a window around a message of the shared thread, and a jump to a date
        let mid = try #require(try reader.key(ofMessage: f.expected[31]))
        #expect(try reader.around(scope: scope, key: mid.key, before: 4, after: 4).map(\.id) == Array(f.expected[27...35]))
        let at = try #require(try reader.firstMessage(scope: scope, atOrAfter: base + 20 * day))
        let all = try reader.latest(scope: scope, limit: 500)
        #expect(all.first { $0.tsMs >= base + 20 * day }?.id == at.id)
        // month counts and per-service counts add up to each message once
        #expect(try reader.monthCounts(scope: scope).reduce(0) { $0 + $1.count } == 62)
        let byID = Dictionary(try reader.conversations(includeHidden: true).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var perService: [ServiceKey: Int] = [:]
        for t in p.threadIDs { for (k, v) in byID[t]?.serviceCounts ?? [:] { perService[k, default: 0] += v } }
        #expect(perService == [.imessage: 15 + 12, .sms: 15, .messenger: 20])
        #expect(perService.values.reduce(0, +) == 62)
    }

    @Test func serviceFilterAndOneThreadShowEachMessageOnce() throws {
        let f = try SharedThreadFixture(); defer { f.cleanup() }
        let p = try f.person()
        let reader = try ArchiveReader(root: f.t.root)
        for (services, want) in [([ServiceKey.imessage], 27), ([.sms], 15), ([.messenger], 20), ([.sms, .imessage], 42), ([.imessage, .messenger], 47)] {
            let s = MessageScope(threads: p.threadIDs, services: Set(services))
            let rows = try readAll(reader, s, size: 6)
            #expect(rows.count == want, "\(services)")
            #expect(Set(rows.map(\.id)).count == rows.count, "\(services)")
            #expect(rows.map(\.id) == f.expected.filter { id in rows.contains { $0.id == id } }, "\(services)")
            #expect(try reader.messageCount(scope: s) == want)
            #expect(try reader.monthCounts(scope: s).reduce(0) { $0 + $1.count } == want)
        }
        // the person's threads one at a time (the shared one listed twice by its handles still reads once)
        let sharedTwice = MessageScope(threads: [f.shared, f.shared])
        #expect(try readAll(reader, sharedTwice, size: 4).count == 30)
        #expect(try readAll(reader, MessageScope(threads: [f.messenger, f.shared, f.messenger]), size: 4).count == 50)
    }

    @Test func reviewBriefCountsEachServiceOnce() throws {
        let f = try SharedThreadFixture(); defer { f.cleanup() }
        let s = try ReviewService(root: f.t.root)
        let brief = try #require(s.search("Dana Sample", exclude: nil).first)
        let counts = Dictionary(uniqueKeysWithValues: brief.services.map { ($0.key, $0.count) })
        #expect(counts == ["imessage": 27, "sms": 15, "messenger": 20])
    }

    @Test func handlesInSeparateThreadsAreUnchanged() throws {
        let t = try TestArchive(); defer { t.cleanup() }
        let b = PeopleBuilder(t)
        try b.phone("212-555-0171", name: "Robin Example", count: 30, start: base, step: 2 * day, tag: "a")
        try b.phone("robin.example@example.com", name: "Robin Example", count: 12, start: base + day, step: 3 * day, services: ["imessage"], tag: "b")
        try b.meta(.messenger, name: "Robin Example", count: 20, start: base, step: 4 * day, tag: "c")
        try PeopleStore.rematch(db: t.db)
        let p = try #require(try b.index().persons.values.first { $0.name == "Robin Example" })
        #expect(p.handles.count == 3 && p.threadIDs.count == 3)
        #expect(p.threadIDs == p.handles.flatMap(\.threadIDs).sorted())
        let rows = try t.db.prepare("SELECT id FROM message WHERE canonical_id IS NULL ORDER BY ts_ms, id")
        var expected: [Int64] = []
        while try rows.step() { expected.append(rows.int(0)) }
        let reader = try ArchiveReader(root: t.root)
        let scope = MessageScope(threads: p.threadIDs)
        #expect(try readAll(reader, scope, size: 7).map(\.id) == expected)
        #expect(expected.count == 62)
        #expect(try reader.messageCount(scope: scope) == 62)
        #expect(try reader.monthCounts(scope: scope).reduce(0) { $0 + $1.count } == 62)
        let brief = try #require(try ReviewService(root: t.root).search("Robin Example", exclude: nil).first)
        #expect(Dictionary(uniqueKeysWithValues: brief.services.map { ($0.key, $0.count) }) == ["imessage": 27, "sms": 15, "messenger": 20])
    }
}
