#if DEBUG
import Foundation
import Marfa
import Testing

/// The IDs an app makes for the items it creates, held to the rule the core applies to a new item's ID.
@Suite(.timeLimit(.minutes(1)))
struct ItemIDs {
    static func milliseconds(of id: String) -> UInt64 {
        UInt64(id.replacing("-", with: "").prefix(12), radix: 16)!
    }

    @Test(arguments: CopyKind.allCases)
    func aMadeIDIsOneTheCopyKeepsAsItsItem(kind: CopyKind) async throws {
        let copy = try await kind.open()
        let now = ItemID.make()
        let past = ItemID.make(at: Date(timeIntervalSince1970: 1_577_836_800))
        for id in [now, past] {
            #expect(ItemID.isValid(id))
            let write = try await copy.items.create(
                Draft(type: "core.note", properties: ["title": "kept", "body": "b"], id: id))
            #expect(write.itemId == id)
            #expect(try await copy.items.get(id)?.id == id)
        }
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aCopyRefusesTextThatIsNotAnIDAsTheCheckDoes(kind: CopyKind) async throws {
        let copy = try await kind.open()
        for text in Self.notIDs {
            #expect(!ItemID.isValid(text))
            await #expect(throws: (any Error).self) {
                try await copy.items.create(
                    Draft(type: "core.note", properties: ["title": "refused", "body": "b"], id: text))
            }
        }
        await copy.close()
    }

    @Test func idsMadeLaterSortLater() {
        let ids = (0..<10_000).map { _ in ItemID.make() }
        #expect(ids == ids.sorted())
        #expect(Set(ids).count == ids.count)
    }

    @Test func anIDCarriesTheDateItWasMadeAt() {
        let early = Date(timeIntervalSince1970: 1_577_836_800.123)
        let late = Date(timeIntervalSince1970: 1_893_456_000.5)
        let first = ItemID.make(at: early)
        let second = ItemID.make(at: late)
        #expect(Self.milliseconds(of: first) == 1_577_836_800_123)
        #expect(Self.milliseconds(of: second) == 1_893_456_000_500)
        #expect(first < second)
        #expect(ItemID.isValid(first) && ItemID.isValid(second))
    }

    @Test func aMadeIDForTheSameMillisecondIsStillDistinct() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(Set((0..<200).map { _ in ItemID.make(at: date) }).count == 200)
    }

    @Test(arguments: [
        Date.distantPast, Date.distantFuture, Date(timeIntervalSince1970: -1), Date(timeIntervalSince1970: .infinity),
        Date(timeIntervalSince1970: -.infinity), Date(timeIntervalSince1970: .nan),
    ])
    func aDateAnIDCannotCarryIsHeldToTheNearestOneItCan(date: Date) {
        #expect(ItemID.isValid(ItemID.make(at: date)))
    }

    @Test func nowIsCloseToTheClock() {
        let before = UInt64(Date.now.timeIntervalSince1970 * 1000)
        let made = Self.milliseconds(of: ItemID.make())
        #expect(made >= before - 1 && made < before + 5_000)
    }

    static let notIDs = [
        "",
        "0192F1A0-6B2C-7D3E-8F40-5A6B7C8D9E0F",
        "0192f1a0-6b2c-4d3e-8f40-5a6b7c8d9e0f",
        "0192f1a0-6b2c-7d3e-cf40-5a6b7c8d9e0f",
        "0192f1a0-6b2c-7d3e-0f40-5a6b7c8d9e0f",
        "0192f1a06b2c7d3e8f405a6b7c8d9e0f",
        "0192f1a0-6b2c-7d3e-8f40-5a6b7c8d9e0",
        "0192f1a0-6b2c-7d3e-8f40-5a6b7c8d9e0f0",
        "0192f1a0-6b2c-7d3e-8f40-5a6b7c8d9e0f\n",
        " 0192f1a0-6b2c-7d3e-8f40-5a6b7c8d9e0f",
        "0192f1a0-6b2c-7d3e-8f40-5a6b7c8d9e0g",
        "not-an-id",
    ]
}
#endif
