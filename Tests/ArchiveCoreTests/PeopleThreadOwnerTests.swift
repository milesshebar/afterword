import Testing
import Foundation
@testable import ArchiveCore

/// A 1:1 thread can have two members who are different people. Which person owns it must not depend on dictionary order:
/// the same data used to give a different list, and so a different people count, from one start to the next.
@Suite struct PeopleThreadOwnerTests {
    @Test func aThreadSharedByTwoPeopleBelongsToTheLowestPersonWhateverTheIds() {
        for offset in Int64(0)..<60 {
            // Many id sets, so a dictionary that yields its keys in another order each time would show in one of them.
            let a = 100 + offset * 7, b = a + 3, others = (0..<20).map { a + 10 + Int64($0) * 5 }
            var handles = [MatchHandle(id: a, normalized: "fb:ann a", kind: "facebook-name", threadID: 1, names: [], messages: 5),
                           MatchHandle(id: b, normalized: "+12125550100", kind: "phone", threadID: 1, names: [], messages: 5)]
            var threads: [Int64: [Int64]] = [a: [1], b: [1, 2]]
            for (i, o) in others.enumerated() {
                handles.append(MatchHandle(id: o, normalized: "+1212555\(String(format: "%04d", 200 + i))", kind: "phone", threadID: 10 + Int64(i), names: [], messages: 3))
                threads[o] = [10 + Int64(i)]
            }
            let idx = PeopleIndex.build(handles: handles, threadsByHandle: threads, raws: [:], auto: [], ambiguous: [], overrides: OverrideSet(), source: .computed)
            #expect(idx.personOfThread[1] == a)             // shared by a and b: the lower id wins
            #expect(idx.personOfThread[2] == b)             // only b's
            #expect(idx.persons.count == handles.count)
        }
    }
}
