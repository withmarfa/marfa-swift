import Foundation
import Synchronization
import Testing

@testable import Marfa
@testable import MarfaAPI

extension LiveWorkingCopies {
    @Suite(
        .enabled(if: Live.server != nil, "set MARFA_API_URL and MARFA_API_KEY to run against a server"),
        .timeLimit(.minutes(2)))
    struct LiveTransfers {
        private static func write(_ name: String, _ text: String) throws -> URL {
            let url = try transferFolder().appendingPathComponent(name)
            try Data(text.utf8).write(to: url)
            return url
        }

        @Test func aCSVImportsIntoItemsPreviewedConfirmedRerunUnchangedAndExportedBack() async throws {
            let server = try #require(Live.server)
            let suffix = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
            let type = "app.swift\(suffix).entry"
            _ = try await Client(server).register(
                itemType: .init(
                    fields: .init(additionalProperties: [
                        "title": .init(_type: .string, required: true), "note": .init(_type: .string),
                    ]), id: type))
            let file = try Self.write("entries.csv", "Title,Note\nAlpha,first\nBeta,second\nGamma,third\n")
            let options = ImportOptions(map: ["Title": "title", "Note": "note"], matchKey: "Title")

            let prepared = try await server.prepareImport(
                file: file, to: .items(type: type, name: "entries"), options: options)
            #expect(prepared.preview.counts.new == 3)
            let report = try await prepared.confirm()
            #expect(report.created == 3 && report.saved && report.complete && presentAndEmpty(report.refused))

            let again = try await server.prepareImport(
                file: file, to: .items(type: type, name: "entries"), options: options)
            #expect(again.preview.counts.new == 0 && again.preview.counts.unchanged == 3)
            let rerun = try await again.confirm()
            #expect(rerun.created == 0 && rerun.updated == 0 && rerun.unchanged == 3)

            let exported = try Self.write("out.csv", "old").deletingLastPathComponent().appendingPathComponent(
                "back.csv")
            let summary = try await server.exportItems(.type(type), to: exported)
            #expect(summary.records == 3)
            let lines = try String(contentsOf: exported, encoding: .utf8).components(separatedBy: "\r\n").filter {
                !$0.isEmpty
            }
            #expect(lines.count == 4 && lines[0].hasPrefix("id,"), "\(lines)")
            for word in ["Alpha", "Beta", "Gamma", "first", "second", "third"] {
                #expect(lines.joined(separator: "\n").contains(word))
            }
        }

        @Test func aCSVImportsIntoANewTableWithColumnKindsAndItsRowsExportBack() async throws {
            let server = try #require(Live.server)
            let title = "Cellar \(UUID().uuidString.prefix(8))"
            let file = try Self.write("cellar.csv", "Code,Count\n007,3\n042,5\n")
            let options = ImportOptions(kinds: ["Code": "string", "Count": "integer"])

            let prepared = try await server.prepareImport(file: file, to: .newTable(title: title), options: options)
            #expect(prepared.preview.counts.new == 2)
            let report = try await prepared.confirm()
            #expect(report.created == 2 && report.saved && report.complete)
            let itemID = try #require(tableID(report.table))

            let exported = try transferFolder().appendingPathComponent("rows.csv")
            let rows = try await server.exportRows(item: itemID, table: "table", to: exported)
            #expect(rows.records == 2)
            let text = try String(contentsOf: exported, encoding: .utf8)
            #expect(text.contains("007") && text.contains("042"))
        }

        @Test func aTaskCanceledAsThePreviewArrivesLeavesTheTransferCanceled() async throws {
            let server = try #require(Live.server)
            let file = try Self.write("cellar.csv", "Code\n001\n")
            let seen = Mutex<String?>(nil)

            // The task is canceled from inside, so it is its own and the reading after it is not canceled too.
            let task = Task {
                try await server.prepareImport(
                    file: file, to: .newTable(title: "Canceled \(UUID().uuidString.prefix(8))"),
                    onUpdate: { transfer in
                        seen.withLock { $0 = transfer.id }
                        if transfer.phase == .previewed { withUnsafeCurrentTask { $0?.cancel() } }
                    })
            }
            var thrown: (any Error)?
            do { _ = try await task.value } catch { thrown = error }

            #expect(thrown is CancellationError, "\(String(describing: thrown))")
            let id = try #require(seen.withLock { $0 })
            #expect(try await server.transfer(id).phase == .canceled)
        }

        private static func entryType(_ server: Server, owner: String = "app") async throws -> String {
            let suffix = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
            let type = "\(owner).swift\(suffix).entry"
            _ = try await Client(server).register(
                itemType: .init(
                    fields: .init(additionalProperties: ["title": .init(_type: .string, required: true)]), id: type))
            return type
        }

        private static func entries(_ server: Server, type: String, rows: Int) async throws {
            let text = "Title\n" + (1...rows).map { "Entry \($0)" }.joined(separator: "\n") + "\n"
            let prepared = try await server.prepareImport(
                file: try write("many.csv", text), to: .items(type: type, name: "many"),
                options: ImportOptions(map: ["Title": "title"], matchKey: "Title"))
            _ = try await prepared.confirm()
        }

        private static func present(_ server: Server, type: String) async throws -> Int {
            let file = try transferFolder().appendingPathComponent("present.csv")
            return Int(try await server.exportItems(.type(type), to: file).records)
        }

        private static func entry(_ server: Server, type: String, titles: [String]) async throws {
            let text = "Title\n" + titles.joined(separator: "\n") + "\n"
            let prepared = try await server.prepareImport(
                file: try write("titled.csv", text), to: .items(type: type, name: "titled"),
                options: ImportOptions(map: ["Title": "title"], matchKey: "Title"))
            _ = try await prepared.confirm()
        }

        @Test func anExportByAFilterAloneWritesTheItemsItMatchesAndRefusesSeveralTypes() async throws {
            let server = try #require(Live.server)
            // A filter alone matches no `app.` item: the server leaves hidden types out of it.
            let first = try await Self.entryType(server, owner: "user")
            let second = try await Self.entryType(server, owner: "user")
            let word = "Same\(UUID().uuidString.prefix(8))"
            try await Self.entry(server, type: first, titles: [word, "Other \(word)"])
            let filter = #"properties.title eq "\#(word)""#

            let narrowed = try transferFolder().appendingPathComponent("narrowed.csv")
            let summary = try await server.exportItems(.filter(filter), to: narrowed)
            #expect(summary.records == 1)
            let text = try String(contentsOf: narrowed, encoding: .utf8)
            #expect(text.contains(word) && !text.contains("Other"), "\(text)")

            try await Self.entry(server, type: second, titles: [word])
            let refused = try transferFolder().appendingPathComponent("refused.csv")
            let error = await Task { try await server.exportItems(.filter(filter), to: refused) }.result.failure
            let thrown = try #require(error as? TransferFailure, "\(String(describing: error))")
            #expect(thrown.kind == .failed && thrown.code == "invalid_export")
            #expect(thrown.message.contains(first) && thrown.message.contains(second), "\(thrown.message)")
            #expect(!FileManager.default.fileExists(atPath: refused.path))
        }

        @Test func aPreviewCanceledByIDThenConfirmedThrowsACanceledFailure() async throws {
            let server = try #require(Live.server)
            let prepared = try await server.prepareImport(
                file: try Self.write("c.csv", "Code\n001\n"),
                to: .newTable(title: "Canceled \(UUID().uuidString.prefix(8))"))

            let canceled = try await server.cancelTransfer(prepared.id)
            let error = await Task { try await prepared.confirm() }.result.failure

            #expect(canceled.transfer?.phase == .canceled)
            let thrown = try #require(error as? TransferFailure, "\(String(describing: error))")
            #expect(thrown.kind == .canceled && thrown.id == prepared.id)
        }

        @Test func aCancelOfAnotherKeysTransferAnswersItsStatusAndCancelsIt() async throws {
            let server = try #require(Live.server)
            let made = try await server.createKey(
                NewAPIKey(label: "transfer cancel live", source: "live-\(UUID().uuidString.prefix(8).lowercased())"))
            let other = try Server(url: server.url, key: made.secret)
            let prepared = try await other.prepareImport(
                file: try Self.write("other.csv", "Code\n001\n"),
                to: .newTable(title: "Other \(UUID().uuidString.prefix(8))"))

            let canceled = try await server.cancelTransfer(prepared.id)
            let own = try await other.transfer(prepared.id)
            try await server.revoke(key: made.key.id)

            #expect(canceled.transfer == nil)
            let status = try #require(canceled.status, "\(canceled)")
            #expect(status.id == prepared.id && !status.yours)
            #expect(own.id == prepared.id && own.phase == .canceled, "\(status.phase) then \(own.phase)")
        }

        @Test func aWritingImportCanceledByTheTaskEndsWithWhatWasSavedInTheReport() async throws {
            let server = try #require(Live.server)
            let type = try await Self.entryType(server)
            let rows = 2000
            let text = "Title\n" + (1...rows).map { "Row \($0)" }.joined(separator: "\n") + "\n"
            let prepared = try await server.prepareImport(
                file: try Self.write("big.csv", text), to: .items(type: type, name: "big"),
                options: ImportOptions(map: ["Title": "title"], matchKey: "Title"))

            let task = Task {
                try await prepared.confirm(onUpdate: { transfer in
                    if transfer.phase == .writing { withUnsafeCurrentTask { $0?.cancel() } }
                })
            }
            let result = await task.result

            let present = try await Self.present(server, type: type)
            #expect(TransferSession.ended.contains(try await server.transfer(prepared.id).phase))
            switch result {
            case .success(let report):
                #expect(try counted(report.created) + counted(report.updated) == present)
            case .failure(let error):
                let thrown = try #require(error as? TransferFailure, "\(error)")
                #expect(thrown.kind == .canceled)
                let report = try #require(thrown.transfer?.report?.value1)
                #expect(try counted(report.created) + counted(report.updated) == present)
            }
        }

        @Test func anExportCanceledWhileItReadsEndsAndLeavesNoFile() async throws {
            let server = try #require(Live.server)
            let type = try await Self.entryType(server)
            try await Self.entries(server, type: type, rows: 2000)
            let destination = try transferFolder().appendingPathComponent("out.csv")
            let seen = Mutex<String?>(nil)

            let task = Task {
                try await server.exportItems(
                    .type(type), to: destination,
                    onUpdate: { transfer in
                        seen.withLock { $0 = transfer.id }
                        withUnsafeCurrentTask { $0?.cancel() }
                    })
            }
            let result = await task.result

            let id = try #require(seen.withLock { $0 })
            let ended = try await server.transfer(id)
            #expect([.canceled, .completed].contains(ended.phase))
            switch result {
            case .success: Issue.record("an export canceled at its start reported success")
            case .failure(let error):
                if let thrown = error as? TransferFailure {
                    #expect(thrown.code == "download_canceled" && ended.phase == .completed)
                } else {
                    #expect(error is CancellationError, "\(error)")
                    #expect(ended.phase == .canceled)
                    #expect(!FileManager.default.fileExists(atPath: destination.path))
                    do {
                        _ = try await server.download(
                            "/transfers/\(id)/file", query: [], accepting: "*/*", to: destination,
                            timeout: .seconds(10), intact: { _ in true })
                        Issue.record("a canceled export served a file")
                    } catch {
                        guard case .notFound(let code, _, _) = error else {
                            Issue.record("expected not found, got \(error)")
                            return
                        }
                        #expect(code == "transfer_file_not_found")
                    }
                }
            }
        }

        @Test func aCompletedExportIsDownloadedAgainByID() async throws {
            let server = try #require(Live.server)
            let title = "Again \(UUID().uuidString.prefix(8))"
            let prepared = try await server.prepareImport(
                file: try Self.write("again.csv", "Code\n001\n002\n"), to: .newTable(title: title))
            let itemID = try #require(tableID(try await prepared.confirm().table))
            let folder = try transferFolder()
            let seen = Mutex<String?>(nil)
            let first = try await server.exportRows(
                item: itemID, table: "table", to: folder.appendingPathComponent("first.csv"),
                onUpdate: { transfer in seen.withLock { $0 = transfer.id } })
            let id = try #require(seen.withLock { $0 })

            let again = try await server.downloadExport(id, to: folder.appendingPathComponent("again.csv"))

            #expect(again.records == first.records && again.sizeBytes == first.sizeBytes)
            #expect(
                try Data(contentsOf: folder.appendingPathComponent("again.csv"))
                    == Data(contentsOf: folder.appendingPathComponent("first.csv")))
        }
    }
}

// Each takes the field as both the current pin and the next one type it.
private func presentAndEmpty<Element>(_ list: [Element]?) -> Bool { list?.isEmpty == true }
private func tableID(_ table: String?) -> String? { table }
private func tableID(_ table: MarfaNullable<String>?) -> String? { table?.value }
private func counted(_ count: Int?) throws -> Int { try #require(count) }
