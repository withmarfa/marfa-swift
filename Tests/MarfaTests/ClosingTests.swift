import Foundation
import MarfaCore
import MarfaTypes
import Synchronization
import Testing

@testable import Marfa

private func isClosed(_ error: any Error) -> Bool {
    if case Marfa.MarfaError.closed = error { true } else { false }
}

private func refused(_ what: String, _ call: () async throws -> Void) async {
    do {
        try await call()
        Issue.record("\(what) worked on a closed copy")
    } catch {
        #expect(isClosed(error), "\(what) threw \(error), not closed")
    }
}

// Runs a task on the thread that resumes it, inside that call, so a test can hold the thread up with what it still owns.
private final class ResumingThread: TaskExecutor {
    private let beforeResuming: @Sendable () -> Void

    init(beforeResuming: @escaping @Sendable () -> Void = {}) { self.beforeResuming = beforeResuming }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        beforeResuming()
        job.runSynchronously(on: asUnownedTaskExecutor())
    }
}

private func holdingThisThread(until work: @escaping @Sendable () async -> Void) {
    let done = DispatchSemaphore(value: 0)
    Task.detached {
        await work()
        done.signal()
    }
    done.wait()
}

@Suite(.timeLimit(.minutes(1)))
struct Closing {
    @Test func closingReleasesTheStoreSoTheNextOpenerWrites() async throws {
        let store = temporaryStore()
        let first = try await WorkingCopy.open(store: store)
        #expect(first.handle == .writer)
        let held = try await WorkingCopy.open(store: store)
        #expect(held.handle == .reader, "the writer's claim was not held, so this proves nothing")
        await held.close()

        try await bounded("close") { await first.close() }

        let second = try await WorkingCopy.open(store: store)
        #expect(second.handle == .writer, "the closed copy still held the store")
        await second.close()
    }

    @Test func aCopyClosedAtOnceIsReleasedThoughTheThreadThatOpenedItIsHeldUp() async throws {
        let store = temporaryStore()
        let next = Mutex<Marfa.Handle?>(nil)
        try await withTaskExecutorPreference(ResumingThread()) {
            let first = try await WorkingCopy.open(store: store)
            holdingThisThread {
                await first.close()
                let second = try? await WorkingCopy.open(store: store)
                next.withLock { $0 = second?.handle }
                await second?.close()
            }
        }
        #expect(next.withLock { $0 } == .writer)
    }

    @Test func aCopyClosedWhileItsKeyChangesIsReleasedThoughTheChangeIsHeldUp() async throws {
        let store = temporaryStore()
        let (path, url) = (store.path, "http://127.0.0.1:1")
        let open = { @Sendable (key: String) in try Core.open(path: path, url: url, key: key, renewer: nil) }
        let reopened = Mutex(false)
        let closing = DispatchSemaphore(value: 0)
        let looked = DispatchSemaphore(value: 0)
        let holder = CoreHolder(
            try open("old-key"),
            reopen: { opening in
                let core = try open(opening.key)
                reopened.withLock { $0 = true }
                closing.wait()
                return core
            })
        let copy = WorkingCopy(holder: holder, hasServer: true)
        let heldOnceClosed = ResumingThread {
            guard holder.isClosed else { return }
            looked.wait()
            looked.signal()
        }
        let changing = Task(executorPreference: heldOnceClosed) { try await copy.use(.stub("new-key")) }
        try await eventually("the store was opened again") { reopened.withLock { $0 } }
        holder.refuseNewCalls()
        closing.signal()
        await copy.close()

        let next = try? await WorkingCopy.open(store: store)
        looked.signal()
        #expect(next?.handle == .writer)
        await #expect { try await changing.value } throws: { isClosed($0) }
        await next?.close()
    }

    @Test func closingTwiceAtOnceReturnsOnlyOnceTheStoreIsReleased() async throws {
        let store = temporaryStore()
        let copy = try await WorkingCopy.open(store: store)
        try await bounded("both closes") {
            async let first: Void = copy.close()
            async let second: Void = copy.close()
            _ = await (first, second)
        }
        await copy.close()
        let next = try await WorkingCopy.open(store: store)
        #expect(next.handle == .writer)
        await next.close()
    }

    @Test func everyCallOnAClosedCopyThrowsClosed() async throws {
        let copy = try await WorkingCopy.open(store: temporaryStore())
        await copy.close()

        await refused("status") { _ = try await copy.status() }
        await refused("hydrate") { _ = try await copy.hydrate(types: ["core.note"], tier: .feed) }
        await refused("declareTypes") { try await copy.declareTypes([]) }
        await refused("declaredTypes") { _ = try await copy.declaredTypes() }
        await refused("catchUp") { _ = try await copy.catchUp() }
        await refused("search") { _ = try await copy.search("a") }
        await refused("items.list") { _ = try await copy.items.list() }
        await refused("items.get") { _ = try await copy.items.get("a") }
        await refused("items.thumbnail") { _ = try await copy.items.thumbnail("a") }
        await refused("items.create") {
            _ = try await copy.items.create(Marfa.Draft(type: "core.note", properties: [:], tier: .feed))
        }
        await refused("items.delete") { _ = try await copy.items.delete("a") }
        await refused("edges.from") { _ = try await copy.edges.from("a") }
        await refused("edges.to") { _ = try await copy.edges.to("a") }
        await refused("edges.ofType") { _ = try await copy.edges.ofType("attached-to") }
        await refused("edges.create") { _ = try await copy.edges.create(from: "a", to: "b", type: "attached-to") }
        await refused("tags.add") { _ = try await copy.tags.add("t", to: "a") }
        await refused("metadata.replaceTags") { _ = try await copy.metadata.replaceTags(of: "a", with: ["t"]) }
        await refused("extensions.write") { _ = try await copy.extensions.write("n", [:], on: "a") }
        await refused("extensions.delete") { _ = try await copy.extensions.delete("n", from: "a") }
        await refused("blobs.withFile") { try await copy.blobs.withFile("h") { _ in } }
        await refused("blobs.isHeld") { _ = try await copy.blobs.isHeld("h") }
        await refused("queue.all") { _ = try await copy.queue.all() }
        await refused("queue.drain") { _ = try await copy.queue.drain() }
        await refused("queue.forgetAnswered") { _ = try await copy.queue.forgetAnswered() }
        await refused("queue.forgetAnswered(ids:)") { _ = try await copy.queue.forgetAnswered(ids: ["a"]) }
        await refused("queue.release") { _ = try await copy.queue.release("a") }
        await refused("queue.withdraw") { _ = try await copy.queue.withdraw("a") }
        await refused("queue.discard") { _ = try await copy.queue.discard("a") }
        await refused("catalog.itemTypes") { _ = try await copy.catalog.itemTypes() }
        await refused("catalog.edgeType") { _ = try await copy.catalog.edgeType("attached-to") }
        await refused("use") { try await copy.use(.stub("k")) }

        var heard = copy.changes().makeAsyncIterator()
        #expect(await heard.next() == nil, "a stream from a closed copy was left open")
    }

    // The close starts once any call has completed, so both outcomes happen on every run.
    @Test func aCallRacingCloseCompletesOrThrowsClosed() async throws {
        let store = temporaryStore()
        let copy = try await WorkingCopy.open(store: store)
        let completed = Mutex(0)
        let outcomes = try await bounded("the race") {
            await withTaskGroup(of: [String].self) { group in
                for _ in 0..<8 {
                    group.addTask {
                        var seen: [String] = []
                        while true {
                            do {
                                _ = try await copy.queue.all()
                                completed.withLock { $0 += 1 }
                                seen.append("completed")
                            } catch {
                                seen.append(isClosed(error) ? "closed" : "\(error)")
                                return seen
                            }
                        }
                    }
                }
                group.addTask {
                    while completed.withLock({ $0 }) == 0 { await Task.yield() }
                    await copy.close()
                    return []
                }
                return await group.reduce(into: []) { $0 += $1 }
            }
        }
        #expect(Set(outcomes) == ["completed", "closed"], "\(Set(outcomes))")
        let next = try await WorkingCopy.open(store: store)
        #expect(next.handle == .writer)
        await next.close()
    }

    @Test func aSecondCloseReturnsOnlyOnceTheCoreIsDropped() async throws {
        let probe = DropProbe()
        defer { probe.gate.signal() }
        let copy = WorkingCopy(holder: CoreHolder(FakeCore.writer(probe: probe)), hasServer: false)
        let first = Task { await copy.close() }
        try await eventually("the drop began") { probe.hasStarted }
        let returned = Mutex(false)
        let second = Task {
            await copy.close()
            returned.withLock { $0 = true }
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(!returned.withLock { $0 }, "a second close returned while the core was still being dropped")
        probe.gate.signal()
        try await bounded("both closes") {
            await first.value
            await second.value
        }
        #expect(returned.withLock { $0 })
    }

    @Test func closeWaitsForARunningCallWhichThenCompletes() async throws {
        let core = FakeCore.writer()
        core.save()
        let holder = CoreHolder(core)
        let copy = WorkingCopy(holder: holder, hasServer: false)
        let gate = core.holdNextRead()
        defer { gate.signal() }
        let running = Task { try await holder.run { try $0.dataVersion() } }
        try await eventually("the read is held") { core.aReadWasHeld }
        let closed = Mutex(false)
        let closing = Task {
            await copy.close()
            closed.withLock { $0 = true }
        }
        try await eventually("new calls are refused") {
            do {
                _ = try await copy.status()
                return false
            } catch {
                return isClosed(error)
            }
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(!closed.withLock { $0 }, "close returned while a call was running")
        gate.signal()
        #expect(try await bounded("the call") { try await running.value } == 1)
        try await bounded("close") { await closing.value }
    }
}

@Suite(.timeLimit(.minutes(1)))
struct ChangingTheKey {
    @Test func aQueuedWriteSurvivesTheSwapAndIsSentWithTheNewKey() async throws {
        let server = try await LocalServer.start(contract: marfaContractVersion, answer: Waiting.hydrating)
        defer { server.stop() }
        let store = temporaryStore()
        let copy = try await WorkingCopy.open(store: store, server: try Server(url: server.url, key: "old-key"))
        _ = try await copy.hydrate(types: ["core.note"], tier: .feed)
        let created = try await copy.items.create(
            Marfa.Draft(type: "core.note", properties: ["title": "a"], tier: .feed))
        #expect(try await copy.queue.all().map(\.id) == [created.id])

        try await bounded("use") { try await copy.use(Server(url: server.url, key: "new-key")) }

        #expect(copy.handle == .writer)
        #expect(try await copy.queue.all().map(\.id) == [created.id], "the queued write did not survive")
        let before = server.log.all.count
        _ = try await copy.queue.drain()
        let sent = server.log.all.dropFirst(before).filter { $0.hasPrefix("POST") }
        #expect(!sent.isEmpty, "the write was not sent")
        #expect(sent.allSatisfy { $0.contains("new-key") && !$0.contains("old-key") }, "\(sent)")

        let other = try await WorkingCopy.open(store: store)
        #expect(other.handle == .reader, "the reopened copy does not hold the writer role")
        await other.close()
        await copy.close()
        let after = try await WorkingCopy.open(store: store)
        #expect(after.handle == .writer)
        await after.close()
    }

    @Test func aLiveFollowEndsBeforeTheStoreIsReopenedAndStartsAgainWithTheNewKey() async throws {
        let server = try await LocalServer.start(contract: marfaContractVersion, answer: Waiting.hydrating)
        defer { server.stop() }
        let copy = try await WorkingCopy.open(
            store: temporaryStore(), server: try Server(url: server.url, key: "old-key"))
        _ = try await copy.hydrate(types: ["core.note"], tier: .feed)
        let heard = Heard(copy.changes())
        try await eventually("the follow asked for events") {
            server.log.all.contains { $0.contains("/events") && $0.contains("old-key") }
        }
        let before = server.log.all.count

        try await bounded("use") { try await copy.use(Server(url: server.url, key: "new-key")) }

        #expect(copy.handle == .writer, "the store was still held when it was reopened")
        try await eventually("the follow started with the new key") {
            server.log.all.dropFirst(before).contains { $0.contains("/events") && $0.contains("new-key") }
        }
        heard.stop()
        try await bounded("close") { await copy.close() }
    }

    @Test func theServerIsAskedWithTheNewKeyAfterwards() async throws {
        let server = try await LocalServer.start(contract: marfaContractVersion, answer: Waiting.hydrating)
        defer { server.stop() }
        let copy = try await WorkingCopy.open(
            store: temporaryStore(), server: try Server(url: server.url, key: "old-key"))
        _ = try await copy.hydrate(types: ["core.note"], tier: .feed)
        #expect(server.log.all.last?.contains("old-key") == true, "the old key was never sent, so this proves nothing")
        let before = server.log.all.count

        try await copy.use(Server(url: server.url, key: "new-key"))
        _ = try await copy.catchUp()

        let after = Array(server.log.all.dropFirst(before))
        #expect(after.allSatisfy { !$0.contains("old-key") }, "\(after)")
        // The catch-up reads the server's root with no key first, to learn its release.
        let keyed = after.filter { $0.lowercased().contains("\r\nauthorization:") }
        #expect(!keyed.isEmpty, "\(after)")
        #expect(keyed.allSatisfy { $0.contains("new-key") }, "\(after)")
        await copy.close()
    }

    @Test func aCopyWithNoServerHasNoKeyToChange() async throws {
        let copy = try await WorkingCopy.open(store: temporaryStore())
        do {
            try await copy.use(.stub("k"))
            Issue.record("a copy with no server took a key")
        } catch Marfa.MarfaError.noServer {
        }
        _ = try await copy.queue.all()
        await copy.close()
    }

    @Test func aHeldStreamLeavesTheOldCoresWatchAndTakesAPlaceInTheNewOnes() async throws {
        let old = FakeCore.writer()
        let new = FakeCore.writer()
        let keys = Mutex<[String]>([])
        let copy = WorkingCopy(
            holder: CoreHolder(
                old,
                reopen: { opening in
                    keys.withLock { $0.append(opening.key) }
                    #expect(old.places[0].ended, "the old place in the watch still held the store when it was reopened")
                    return new
                }),
            hasServer: true)
        let heard = Heard(copy.changes())
        try await eventually("the place was taken") { old.places.count == 1 }

        try await bounded("use") { try await copy.use(.stub("new-key")) }

        #expect(keys.withLock { $0 } == ["new-key"])
        try await eventually("the place was taken") { new.places.count == 1 }
        await new.change(0, MarfaCore.Change.applied(event: "item.created", itemId: "n1", edgeId: nil, cursor: "2"))
        try await eventually("the stream heard the new core") { heard.all.count == 1 }
        #expect(heard.stops.isEmpty, "the stream was told the watch stopped")
        try await bounded("close") { await copy.close() }
        #expect(new.places[0].ended)
    }

    @Test func aWatchFailedByTheOldKeyIsGivenAFreshPlaceWithTheNewOne() async throws {
        let old = FakeCore.writer()
        let new = FakeCore.writer()
        let copy = WorkingCopy(holder: CoreHolder(old, reopen: { _ in new }), hasServer: true)
        let heard = Heard(copy.changes())
        await old.change(
            0,
            MarfaCore.Change.watchFailed(
                reason: .Unauthorized(code: "unauthorized", message: "no", server: nil),
                cursor: "3"))
        try await eventually("the stream was told") { heard.stops.count == 1 }
        #expect(new.places.isEmpty)

        try await bounded("use") { try await copy.use(.stub("new-key")) }
        try await eventually("the place was taken") { new.places.count == 1 }
        await new.change(0, MarfaCore.Change.applied(event: "item.created", itemId: "n1", edgeId: nil, cursor: "4"))
        try await eventually("the stream heard the new core") { heard.all.count == 2 }
        #expect(heard.stops.count == 1)
        try await bounded("close") { await copy.close() }
    }

    @Test func aWatchContinuesOnTheNewCore() async throws {
        let old = FakeCore.reader()
        let new = FakeCore.reader()
        let copy = WorkingCopy(holder: CoreHolder(old, reopen: { _ in new }), hasServer: true)
        let heard = Heard(copy.changes())
        await old.change(0, MarfaCore.Change.saved(dataVersion: 1, cursor: ""))
        try await eventually("the old core's save was told") { heard.told(saveOf: 1) }

        try await bounded("use") { try await copy.use(.stub("new-key")) }
        await new.change(0, MarfaCore.Change.saved(dataVersion: 2, cursor: ""))
        try await eventually("the new core's save was told") { heard.told(saveOf: 2) }
        try await bounded("close") { await copy.close() }
    }

    @Test func aCopyThatCannotReopenIsClosedAndItsStreamsEnd() async throws {
        let copy = WorkingCopy(
            holder: CoreHolder(
                FakeCore.writer(), reopen: { _ in throw MarfaCore.MarfaError.Store(message: "cannot open") }),
            hasServer: true)
        var heard = copy.changes().makeAsyncIterator()

        do {
            try await bounded("use") { try await copy.use(.stub("k")) }
            Issue.record("a store that could not be opened was reported opened")
        } catch let error as Marfa.MarfaError {
            #expect(error == .store(message: "cannot open"))
        }
        #expect(await heard.next() == nil)
        await refused("status") { _ = try await copy.status() }
    }

    @Test func aCallMadeWhileTheKeyChangesIsToldToAskAgain() async throws {
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let copy = WorkingCopy(
            holder: CoreHolder(
                FakeCore.writer(),
                reopen: { _ in
                    gate.wait()
                    return FakeCore.writer()
                }),
            hasServer: false)
        let changing = Task { try await copy.holder.replace(.init(key: "k", renewer: nil)) }
        try await eventually("the store was being reopened") {
            do {
                _ = try await copy.status()
                return false
            } catch let error as Marfa.MarfaError {
                guard case .keyChanging = error else { throw error }
                #expect(error.isTransient)
                return true
            }
        }
        await #expect {
            try await copy.holder.replace(.init(key: "again", renewer: nil))
        } throws: { error in
            if case .keyChanging? = error as? Marfa.MarfaError { true } else { false }
        }
        gate.signal()
        try await bounded("replace") { try await changing.value }
        _ = try await copy.status()
        await copy.close()
    }

    @Test func theOldCoreIsDroppedOffTheCooperativePoolWhenTheKeyChanges() async throws {
        let probe = DropProbe()
        probe.gate.signal()
        let copy = WorkingCopy(
            holder: CoreHolder(FakeCore.writer(probe: probe), reopen: { _ in FakeCore.writer() }), hasServer: false)
        try await bounded("replace") { try await copy.holder.replace(.init(key: "k", renewer: nil)) }
        #expect(probe.hasStarted)
        #expect(!probe.droppedInsideATask, "the old core was dropped on the caller's thread")
        await copy.close()
    }

    @Test func theCoreIsDroppedOffTheCooperativePoolWhenTheCopyCloses() async throws {
        let probe = DropProbe()
        probe.gate.signal()
        let copy = WorkingCopy(holder: CoreHolder(FakeCore.writer(probe: probe)), hasServer: false)
        await copy.close()
        #expect(probe.hasStarted)
        #expect(!probe.droppedInsideATask, "the core was dropped on the caller's thread")
    }

    @Test func aReaderStreamAddedDuringTheSwapIsToldToReadAgainAndThenEachSave() async throws {
        let old = FakeCore.reader()
        let new = FakeCore.reader()
        let reopening = DropProbe()
        defer { reopening.gate.signal() }
        let copy = WorkingCopy(
            holder: CoreHolder(
                old,
                reopen: { _ in
                    reopening.begin()
                    reopening.gate.wait()
                    return new
                }),
            hasServer: true)
        let changing = Task { try await copy.use(.stub("new-key")) }
        try await eventually("the store is being reopened") { reopening.hasStarted }
        let heard = Heard(copy.changes())
        new.save()
        reopening.gate.signal()
        try await bounded("use") { try await changing.value }

        try await eventually("the stream was told to read again") { heard.saves.count == 1 }
        try await eventually("the place was taken") { new.places.count == 1 }
        await new.change(0, MarfaCore.Change.saved(dataVersion: 2, cursor: ""))
        try await eventually("the next save was told") { heard.saves.count == 2 }
        try await bounded("close") { await copy.close() }
    }

    @Test func aStreamThatCannotTakeAPlaceInTheWatchIsToldWhyAndEnds() async throws {
        let holder = CoreHolder(FakeCore.writer())
        let feed = Feed(holder: holder, watched: true)
        await holder.close()
        let (stream, continuation) = AsyncStream<Marfa.Change>.makeStream()
        _ = try #require(feed.add(continuation))
        var heard = stream.makeAsyncIterator()
        let told = await heard.next()
        guard case .stopped(let error)? = told?.origin else {
            Issue.record("the stream was told \(String(describing: told))")
            return
        }
        #expect(isClosed(error))
        #expect(await heard.next() == nil)
        #expect(feed.count == 0)
    }

    @Test func aCloseDuringAFailingReopenMakesUseThrowClosed() async throws {
        let reopening = DropProbe()
        defer { reopening.gate.signal() }
        let copy = WorkingCopy(
            holder: CoreHolder(
                FakeCore.writer(),
                reopen: { _ in
                    reopening.begin()
                    reopening.gate.wait()
                    throw MarfaCore.MarfaError.Store(message: "cannot open")
                }),
            hasServer: true)
        let changing = Task { try await copy.use(.stub("k")) }
        try await eventually("the store is being reopened") { reopening.hasStarted }
        let closing = Task { await copy.close() }
        try await Task.sleep(for: .milliseconds(100))
        reopening.gate.signal()
        await closing.value
        do {
            try await bounded("use") { try await changing.value }
            Issue.record("use reported success")
        } catch {
            #expect(isClosed(error), "\(error)")
        }
    }
}
