import Foundation
import MarfaTestSupport
import Synchronization
import Testing

@testable import Marfa

// One at a time: each holds a server thread at its gate for as long as it runs.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ACopyDriversOwnFill {
    typealias Gate = HydrationScript.Gate
    typealias Carried = ADownloadAgain.Carried

    enum Kind: CaseIterable { case first, refill }

    // A driver that fills its copy by itself, held open by the server at a page after `held`, with an edit and an upload
    // waiting. The copy is empty before a `first` fill. Before a `refill` it is stale from a canceled download, with an
    // item pinned.
    struct Filling {
        let kind: Kind
        let script = HydrationScript()
        let server: LocalServer
        let store = temporaryStore()
        let copy: WorkingCopy
        let clock = ManualClock()
        let driver: CopyDriver
        let gate = Gate()
        let queued: [Carried]

        // A drain asks the bin for an item its edit was refused for.
        var pages: [String] {
            server.log.all.filter { $0.hasPrefix("GET /items?") && !$0.contains("state=trashed") }
        }
        var edits: Int { server.log.all.count { $0.hasPrefix("PATCH /items/held?") } }
        var unfinished: Hydration { kind == .first ? .inProgress : .stale }
        var next: String { kind == .first ? "next" : "later" }
        var pinned: [String] { kind == .first ? [] : ["pinned"] }

        init(_ kind: Kind) async throws {
            self.kind = kind
            server = try await script.start()
            script.set(
                "/types",
                [
                    .json(
                        #"{"data":[{"id":"core.note","display_hints":{"title_field":"title"},"fields":{"title":{"type":"string"}}},{"id":"core.file","display_hints":{},"fields":{"blob_ref":{"type":"string"},"title":{"type":"string"},"filename":{"type":"string"},"mime_type":{"type":"string"},"size_bytes":{"type":"number"}}}],"next_cursor":null}"#
                    )
                ])
            copy = try await WorkingCopy.open(store: store, server: try Server(url: server.url, key: "test"))
            switch kind {
            case .first:
                script.set("/items", [.page(["held"], next: "next"), .page(["arrived"]).waiting(on: gate)])
                driver = ADownloadAgain.driver(copy, clock: clock)
            case .refill:
                script.set("/items", [.page(["held", "gone"])])
                _ = try await copy.hydrate(types: ["*"], tier: .library)
                script.set("/items/pinned", [.item("pinned")])
                script.set("/items/bulk-get", [.bulk("pinned")])
                _ = try await copy.pin("pinned")
                let whole = ADownloadAgain.Whole(script: script, server: server, copy: copy)
                let (downloading, download, driver) = try await ADownloadAgain.paused(whole, clock: clock)
                self.driver = driver
                download.cancel()
                await #expect(throws: MarfaError.self) { try await download.value }
                downloading.release()
                script.set("/items", [.page(["more"], next: "later"), .page(["arrived"]).waiting(on: gate)])
            }
            try await Self.waitedOut(clock, until: "the page is asked for") { [gate] in gate.entered.withLock { $0 } }
            // The page after is asked for before the one that came is written.
            let arrived = kind == .first ? "held" : "more"
            try await eventually("the page before is held") { [copy] in
                (try? await copy.items.get(arrived)) != nil
            }
            _ = try await driver.updateAsRead("held", Edit(properties: ["title": "mine"], baseVersion: 1))
            let file = TestRun.folder.appending(path: "upload-\(UUID()).txt")
            try Data("waiting".utf8).write(to: file)
            _ = try await driver.write { try await $0.items.addFile(file) }
            queued = try await copy.queue.all().map(Carried.init)
            try #require(queued.count == 3)
        }

        // Moves the clock at every look, since a waiting drain and a waiting fill look the same to it.
        static func waitedOut(
            _ clock: ManualClock, until what: String, _ condition: () async throws -> Bool
        ) async throws {
            try await eventually(what) {
                clock.advance(by: ACopyDriver.pace.firstHydrationWait)
                return try await condition()
            }
        }

        func waitedOutUntilWhole() async throws {
            try await Self.waitedOut(clock, until: "whole") { try await copy.status().hydration == .complete }
        }

        func reopened() async throws -> WorkingCopy {
            try await WorkingCopy.open(store: store, server: try Server(url: server.url, key: "test"))
        }

        func end() {
            gate.release()
            server.stop()
        }

        func expectNothingLost(in copy: WorkingCopy) async throws {
            #expect(try await copy.queue.all().map(Carried.init) == queued)
            let status = try await copy.status()
            #expect(status.hydration == unfinished && status.pinned == pinned)
            #expect(try await copy.items.get("held")?.title == "mine")
        }

        // The next fill reads the page the stopped one had not reached, and only that one.
        func expectCarriedOn(in copy: WorkingCopy, after pages: Int) async throws {
            try await eventually("whole") { try await copy.status().hydration == .complete }
            #expect(self.pages.count == pages + 1)
            #expect(self.pages.last?.contains("cursor=\(next)") == true, "read again from the first page")
            #expect(try await copy.items.get("arrived") != nil)
            #expect(try await copy.items.get("gone") == nil)
            #expect(try await copy.status().pinned == pinned)
            try await eventually("the edit was sent") { edits == 1 }
        }
    }

    @Test(arguments: Kind.allCases)
    func closingStopsItAndTheNextDriverCarriesItOn(_ kind: Kind) async throws {
        let filling = try await Filling(kind)
        defer { filling.end() }
        try await bounded("the close", within: 5) { await filling.driver.close() }

        let copy = try await filling.reopened()
        try await filling.expectNothingLost(in: copy)
        let pages = filling.pages.count
        filling.script.set("/items", [.page(["arrived"])])
        let driver = ADownloadAgain.driver(copy)
        try await filling.expectCarriedOn(in: copy, after: pages)
        await driver.close()
    }

    @Test(arguments: Kind.allCases)
    func holdingStopsItAndResumingCarriesItOnAtOnce(_ kind: Kind) async throws {
        let filling = try await Filling(kind)
        defer { filling.end() }
        try await bounded("the hold", within: 5) { await filling.driver.hold() }
        try await filling.expectNothingLost(in: filling.copy)
        let pages = filling.pages.count
        filling.script.set("/items", [.page(["arrived"])])
        filling.clock.advance(by: .seconds(600))
        try? await Task.sleep(for: .milliseconds(200))
        #expect(filling.pages.count == pages, "filled while held")

        filling.driver.resume()
        try await filling.expectCarriedOn(in: filling.copy, after: pages)
        await filling.driver.close()
    }

    @Test(arguments: Kind.allCases)
    func signingOutStopsItAndKeepsTheStore(_ kind: Kind) async throws {
        let filling = try await Filling(kind)
        defer { filling.end() }
        let result = try await bounded("the sign-out", within: 5) {
            try await filling.driver.signOut(store: filling.store, using: nil) { _ in .keepStore }
        }
        let unsent = filling.queued.count
        #expect(result == .signedOut(unsent: unsent, discarded: 0, storeRemoved: false, authorization: nil))
        let copy = try await filling.reopened()
        try await filling.expectNothingLost(in: copy)
        await copy.close()
    }

    @Test(arguments: Kind.allCases)
    func stayingSignedInCarriesItOnAtOnceAndNoneStartsWhileTheQuestionIsOpen(_ kind: Kind) async throws {
        let filling = try await Filling(kind)
        defer { filling.end() }
        let asked = Mutex(0)
        let result = try await bounded("the sign-out", within: 10) {
            try await filling.driver.signOut(store: filling.store, using: nil) { _ in
                let pages = filling.pages.count
                filling.script.set("/items", [.page(["arrived"])])
                filling.clock.advance(by: .seconds(600))
                await filling.driver.catchUpNow()
                try? await Task.sleep(for: .milliseconds(200))
                // The stopped fill has ended, so the driver hears the last reason now, and the drain after the question,
                // refused for the same one, tells it nothing.
                await #expect(throws: MarfaError.self) { try await filling.copy.queue.drain() }
                try? await Task.sleep(for: .milliseconds(200))
                #expect(filling.pages.count == pages, "filled while the question was open")
                asked.withLock { $0 = pages }
                return .cancel
            }
        }
        #expect(result == .canceled)
        // No clock moves here, so the fill waited for nothing.
        try await filling.expectCarriedOn(in: filling.copy, after: asked.withLock { $0 })
        await filling.driver.close()
    }

    @Test(arguments: [true, false])
    func aRetryThatComesDueDuringASignOutRunsOnlyIfThePersonStays(stays: Bool) async throws {
        let script = HydrationScript()
        let server = try await script.start()
        defer { server.stop() }
        script.set("/items", [.unavailable])
        let store = temporaryStore()
        let copy = try await WorkingCopy.open(store: store, server: try Server(url: server.url, key: "test"))
        let clock = ManualClock()
        let driver = ADownloadAgain.driver(copy, clock: clock)
        let pages = { @Sendable in server.log.all.count { $0.hasPrefix("GET /items?") } }
        try await eventually("a retry is armed") { pages() > 0 && clock.waiting > 0 }
        _ = try await driver.write { try await $0.items.create(Draft(type: "core.note")) }
        let before = pages()
        script.set("/items", [.page(["held"])])
        let result = try await driver.signOut(store: store, using: nil) { _ in
            clock.advance(by: .seconds(600))
            try? await Task.sleep(for: .milliseconds(200))
            #expect(pages() == before, "filled while signing out")
            return stays ? .cancel : .keepStore
        }
        if stays {
            #expect(result == .canceled)
            try await eventually("whole") { try await copy.status().hydration == .complete }
            await driver.close()
        } else {
            try await Task.sleep(for: .milliseconds(200))
            #expect(pages() == before, "filled after signing out")
        }
    }

    @Test(arguments: Kind.allCases, [true, false])
    func aNewSignInStopsItAndCarriesItOn(_ kind: Kind, throughTheDriver: Bool) async throws {
        let filling = try await Filling(kind)
        defer { filling.end() }
        let pages = filling.pages.count
        filling.script.set("/items", [.page(["arrived"])])
        let server = try Server(url: filling.server.url, key: "new")
        try await bounded("the new sign-in", within: 5) {
            if throughTheDriver {
                try await filling.driver.use(server)
            } else {
                try await filling.copy.use(server)
            }
        }
        try await filling.expectCarriedOn(in: filling.copy, after: pages)
        #expect(filling.pages.last?.contains("Bearer new") == true)
        await filling.driver.close()
    }

    @Test func aSignInRefusedForItsServerStopsNothing() async throws {
        let filling = try await Filling(.first)
        defer { filling.end() }
        let pages = filling.pages.count
        await #expect(throws: MarfaError.self) {
            try await filling.driver.use(try Server(url: #require(URL(string: "http://127.0.0.1:1")), key: "new"))
        }
        filling.script.set("/items", [.page(["arrived"])])
        filling.gate.release()
        try await eventually("whole") { try await filling.copy.status().hydration == .complete }
        #expect(filling.pages.count == pages)
        await filling.driver.close()
    }

    @Test(arguments: Kind.allCases)
    func aNewSignInThatReachesOtherItemsStartsAgainAndKeepsTheQueue(_ kind: Kind) async throws {
        let filling = try await Filling(kind)
        defer { filling.end() }
        filling.script.set("/events", [.reachChanged, .stream(cursor: "60")])
        filling.script.set("/items", [.page(["held", "other"])])
        let pages = filling.pages.count
        let server = try Server(url: filling.server.url, key: "new")
        try await bounded("the new sign-in", within: 5) { try await filling.driver.use(server) }
        // The refused fill is a failure, which the driver waits out.
        try await filling.waitedOutUntilWhole()
        #expect(!filling.pages.dropFirst(pages).contains { $0.contains("cursor=") })
        #expect(try await filling.copy.items.get("other") != nil)
        #expect(try await filling.copy.items.get("gone") == nil)
        #expect(try await filling.copy.queue.all().map(\.id) == filling.queued.map(\.id))
        try await eventually("the edit was sent") { filling.edits >= 1 }
        await filling.driver.close()
    }

    @Test(arguments: Kind.allCases)
    func sendingFirstFinishesItThenSends(_ kind: Kind) async throws {
        let filling = try await Filling(kind)
        defer { filling.end() }
        let pages = filling.pages.count
        filling.script.set("/items", [.page(["arrived"])])
        let asked = Mutex(0)
        let result = try await bounded("the sign-out", within: 10) {
            try await filling.driver.signOut(store: filling.store, using: nil) { _ in
                asked.withLock {
                    $0 += 1
                    return $0 == 1 ? .sendFirst : .cancel
                }
            }
        }
        #expect(result == .canceled)
        #expect(filling.edits == 1)
        try await filling.expectCarriedOn(in: filling.copy, after: pages)
        await filling.driver.close()
    }

    @Test(arguments: Kind.allCases)
    func cancelingASignOutThatSendsFirstStopsItsDownloadAndKeepsTheDriverRunning(_ kind: Kind) async throws {
        let filling = try await Filling(kind)
        defer { filling.end() }
        let gate = Gate()
        defer { gate.release() }
        filling.script.set("/items", [.page(["third"], next: "last"), .page(["arrived"]).waiting(on: gate)])
        let signingOut = Task {
            try await filling.driver.signOut(store: filling.store, using: nil) { _ in .sendFirst }
        }
        for await _ in gate.entries { break }
        signingOut.cancel()
        await #expect(throws: (any Error).self) {
            try await bounded("the canceled sign-out", within: 5) { try await signingOut.value }
        }
        #expect(filling.edits == 0)
        try await filling.expectNothingLost(in: filling.copy)

        filling.script.set("/items", [.page(["arrived"])])
        // No clock moves here, so the driver carries on at once.
        try await eventually("whole") { try await filling.copy.status().hydration == .complete }
        await filling.driver.close()
    }

    @Test func oneThatEndsAsTheDriverClosesLosesNothing() async throws {
        for _ in 0..<5 {
            let filling = try await Filling(.first)
            defer { filling.end() }
            filling.script.set("/items", [.page(["arrived"])])
            async let closed: Void = filling.driver.close()
            filling.gate.release()
            await closed

            let copy = try await filling.reopened()
            #expect(try await copy.queue.all().map(\.id) == filling.queued.map(\.id))
            let driver = ADownloadAgain.driver(copy)
            try await eventually("whole") { try await copy.status().hydration == .complete }
            #expect(try await copy.items.get("arrived") != nil)
            #expect(try await copy.items.get("held") != nil)
            await driver.close()
        }
    }

    @Test func aFillTheAppCalledIsNotStoppedByAClose() async throws {
        let script = HydrationScript()
        let server = try await script.start()
        defer { server.stop() }
        let gate = Gate()
        let copy = try await WorkingCopy.open(store: temporaryStore(), server: try Server(url: server.url, key: "test"))
        script.set("/items", [.page(["held"])])
        _ = try await copy.hydrate(types: ["*"], tier: .library)
        let driver = ADownloadAgain.driver(copy)
        try await eventually("following") { copy.lifecycle.connection == .following }
        script.set("/items", [.page(["held"], next: "next"), .page(["arrived"]).waiting(on: gate)])
        let filled = Task { try await driver.hydrate(CopyHydration(types: ["*"], tier: .library)) }
        for await _ in gate.entries { break }
        let closing = Task { await driver.close() }
        try await Task.sleep(for: .milliseconds(300))
        gate.release()
        try await bounded("the app's fill") { try await filled.value }
        await closing.value
    }
}
