import Foundation
import MarfaAPI
import Synchronization
import Testing

@testable import Marfa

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
            #expect(report.created == 3 && report.saved && report.complete && report.refused.isEmpty)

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
            let itemID = try #require(report.table)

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

        @Test func aCompletedExportIsDownloadedAgainByID() async throws {
            let server = try #require(Live.server)
            let title = "Again \(UUID().uuidString.prefix(8))"
            let prepared = try await server.prepareImport(
                file: try Self.write("again.csv", "Code\n001\n002\n"), to: .newTable(title: title))
            let itemID = try #require(try await prepared.confirm().table)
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
