import Foundation
import Synchronization
import Testing

@testable import Marfa

@Suite(.timeLimit(.minutes(2)))
struct TransferExportTests {
    private static let rioja = "01900000-0000-7000-8000-000000000001"
    private static let fino = "01900000-0000-7000-8000-000000000002"
    private static let cellarRows: [(id: String, values: String)] = [
        (rioja, #"{"name":"Rioja, Reserva","vintage":2019,"note":"=1+1"}"#),
        (fino, #"{"name":"Fino","vintage":2020,"note":null}"#),
    ]

    @Test func exportsTheRowsOfATableAsCSVAndJSONLines() async throws {
        let cellar = Cellar(rows: Self.cellarRows)
        let server = try cellar.server()
        let folder = try transferFolder()

        let csv = folder.appendingPathComponent("wines.csv")
        let report = try await server.exportRows(of: Cellar.item, in: "wines", as: .csv, to: csv)
        #expect(report.records == 2)
        #expect(report.formulaCells == 1)
        #expect(report.guardedCells == 0)
        let written = try String(contentsOf: csv, encoding: .utf8)
        #expect(written.hasPrefix("id,"))
        #expect(written.contains("\"Rioja, Reserva\""))
        #expect(written.contains(Self.fino))

        let lines = folder.appendingPathComponent("wines.jsonl")
        _ = try await server.exportRows(of: Cellar.item, in: "wines", as: .jsonLines, to: lines)
        let objects = try String(contentsOf: lines, encoding: .utf8).split(separator: "\n").map {
            try JSONValue(json: String($0))
        }
        #expect(objects.count == 2)
        #expect(objects.first?.object?["id"]?.string == Self.rioja)
        #expect(objects.first?.object?["vintage"]?.integer == 2019)

        #expect(
            try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["wines.csv", "wines.jsonl"])
    }

    @Test func exportsRowsInEveryWritableFormatAndImportsThemBackUnchanged() async throws {
        let cellar = Cellar(rows: Self.cellarRows)
        let server = try cellar.server()
        let folder = try transferFolder()
        for format in TransferFormat.writable {
            let destination = folder.appendingPathComponent("wines.\(format)")
            let report = try await server.exportRows(of: Cellar.item, in: "wines", as: format, to: destination)
            #expect(report.records == 2, "\(format)")

            let file = try await ImportFile(contentsOf: destination, format: format)
            let prepared = try await server.prepareImport(
                file, to: .rows(item: Cellar.item, table: "wines"), options: ImportOptions(matchID: "id"))
            #expect(
                prepared.preview.counts == PreviewCounts(new: 0, changed: 0, unchanged: 2, refused: 0), "\(format)")
        }
        #expect(cellar.writes.isEmpty)
    }

    @Test func guardsFormulasInDelimitedFilesWhenAskedAndRefusesToInJSON() async throws {
        let cellar = Cellar(rows: Self.cellarRows)
        let server = try cellar.server()
        let folder = try transferFolder()

        let csv = folder.appendingPathComponent("wines.csv")
        let report = try await server.exportRows(
            of: Cellar.item, in: "wines", as: .csv, to: csv, options: ExportOptions(guardFormulas: true))
        #expect(report.guardedCells == 1)
        #expect(try String(contentsOf: csv, encoding: .utf8).contains("'=1+1"))

        let json = folder.appendingPathComponent("wines.json")
        await #expect(throws: MarfaError.self) {
            _ = try await server.exportRows(
                of: Cellar.item, in: "wines", as: .json, to: json, options: ExportOptions(guardFormulas: true))
        }
        await #expect(throws: MarfaError.self) {
            _ = try await server.exportRows(
                of: Cellar.item, in: "wines", as: .xlsx, to: folder.appendingPathComponent("wines.xlsx"))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["wines.csv"])
    }

    @Test func reportsRowValuesTheTableDoesNotDeclareAndRowsNamingAnItemTheCredentialCannotRead() async throws {
        let cellar = Cellar(rows: [
            (Self.rioja, #"{"name":"Rioja","vintage":2019,"cask":"A4"}"#), (Self.fino, #"{"name":"Fino"}"#),
        ])
        let folder = try transferFolder()
        let report = try await cellar.server().exportRows(
            of: Cellar.item, in: "wines", as: .csv, to: folder.appendingPathComponent("wines.csv"))
        #expect(report.undeclaredRecords == 1)
        #expect(report.undeclaredNames == ["cask"])
        #expect(report.rowsWithWithheldItems == 0)
    }

    @Test func exportsItemsOfATypeAcrossPagesWithTheirTags() async throws {
        let scripted = Self.notes(
            pages: [
                #"{"data":[\#(Self.note("n1", "One", tags: ["a", "b"])),\#(Self.note("n2", "Two, too"))],"next_cursor":"p2"}"#,
                #"{"data":[\#(Self.note("n3", "Three"))],"next_cursor":null}"#,
            ])
        let folder = try transferFolder()
        let destination = folder.appendingPathComponent("notes.jsonl")
        let report = try await transferServer(scripted).exportItems(
            .type("user.note"), as: .jsonLines, to: destination)

        #expect(report.records == 3)
        #expect(report.type == "user.note")
        #expect(report.leftOut.isEmpty)
        let objects = try String(contentsOf: destination, encoding: .utf8).split(separator: "\n").map {
            try JSONValue(json: String($0))
        }
        #expect(objects.map { $0.object?["id"]?.string } == ["n1", "n2", "n3"])
        #expect(objects.first?.object?["tags"]?.array?.compactMap(\.string) == ["a", "b"])

        let listings = scripted.requests(to: "/items")
        #expect(listings.count == 2)
        #expect(listings[0].query?.contains("type=user.note") == true)
        #expect(
            listings[0].query?.contains("state=active,archived") == true
                || listings[0].query?.contains("state=active%2Carchived") == true)
        #expect(listings[1].query?.contains("cursor=p2") == true)
    }

    @Test func exportsItemsAsCSVAndCountsItemsOfOtherTypesLeftOut() async throws {
        let scripted = Self.notes(
            pages: [
                #"{"data":[\#(Self.note("n1", "One")),\#(Self.note("t1", "Task", type: "user.task"))],"next_cursor":null}"#
            ])
        let folder = try transferFolder()
        let destination = folder.appendingPathComponent("notes.csv")
        let report = try await transferServer(scripted).exportItems(
            .type("user.note", filter: "properties.title exists"), as: .csv, to: destination)

        #expect(report.records == 1)
        #expect(report.leftOut == ["user.task": 1])
        let written = try String(contentsOf: destination, encoding: .utf8)
        #expect(written.contains("n1"))
        #expect(!written.contains("Task"))
        #expect(scripted.requests(to: "/items").first?.query?.contains("filter=") == true)
    }

    @Test func exportsTheItemsOfAViewWithTheirTagsReadInOneCall() async throws {
        let scripted = ScriptedAuthServer { request in
            switch (request.method, request.path) {
            case ("GET", "/types/user.note"):
                return jsonReply(#"{"id":"user.note","fields":{"title":{"type":"string","label":"Title"}}}"#)
            case ("GET", "/views/v1/items"):
                return jsonReply(
                    #"{"data":[\#(Self.note("n2", "Two")),\#(Self.note("n1", "One"))],"next_cursor":null}"#)
            case ("POST", "/items/bulk-get"):
                return jsonReply(
                    #"{"items":[],"metadata":[{"item_id":"n1","tags":["x"]},{"item_id":"n2","tags":[]}]}"#)
            default: return jsonReply(404, #"{"error":{"code":"not_found","message":"no such route"}}"#)
            }
        }
        let folder = try transferFolder()
        let destination = folder.appendingPathComponent("view.jsonl")
        let report = try await transferServer(scripted).exportItems(.view("v1"), as: .jsonLines, to: destination)

        #expect(report.records == 2)
        let objects = try String(contentsOf: destination, encoding: .utf8).split(separator: "\n").map {
            try JSONValue(json: String($0))
        }
        #expect(objects.map { $0.object?["id"]?.string } == ["n2", "n1"], "the view's order")
        #expect(objects.last?.object?["tags"]?.array?.compactMap(\.string) == ["x"])
        let read = try #require(scripted.requests(to: "/items/bulk-get").first)
        #expect(read.json["ids"] as? [String] == ["n2", "n1"])
    }

    @Test func refusesItemsOfSeveralTypesWithNoneNamedAndWritesNothing() async throws {
        let scripted = Self.notes(
            pages: [
                #"{"data":[\#(Self.note("n1", "One")),\#(Self.note("n2", "Two")),\#(Self.note("t1", "Task", type: "user.task"))],"next_cursor":null}"#
            ])
        let folder = try transferFolder()
        await #expect {
            _ = try await transferServer(scripted).exportItems(
                .filter("properties.title exists"), as: .csv, to: folder.appendingPathComponent("any.csv"))
        } throws: { error in
            guard case .invalid(let message) = error as? MarfaError else { return false }
            return message.contains("more than one type: user.note (2), user.task (1);")
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func refusesASelectionThatMatchesNoItem() async throws {
        let scripted = ScriptedAuthServer { _ in jsonReply(#"{"data":[],"next_cursor":null}"#) }
        let folder = try transferFolder()
        await #expect {
            _ = try await transferServer(scripted).exportItems(
                .filter("properties.title eq \"none\""), as: .csv, to: folder.appendingPathComponent("none.csv"))
        } throws: { error in
            guard case .invalid = error as? MarfaError else { return false }
            return true
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func leavesAnExistingFileAsItWasWhenARequestFailsPartWay() async throws {
        let scripted = Self.notes(
            pages: [
                #"{"data":[\#(Self.note("n1", "One"))],"next_cursor":"p2"}"#,
                #"{"error":{"code":"internal_error","message":"broke"}}"#,
            ], failing: 500)
        let folder = try transferFolder()
        let destination = folder.appendingPathComponent("notes.csv")
        try Data("earlier".utf8).write(to: destination)
        await #expect {
            _ = try await transferServer(scripted).exportItems(.type("user.note"), as: .csv, to: destination)
        } throws: { error in
            guard case .server(let status, _, _, _, _) = error as? MarfaError else { return false }
            return status == 500
        }
        #expect(try String(contentsOf: destination, encoding: .utf8) == "earlier")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["notes.csv"])
    }

    @Test func createsNothingBesideTheDestinationWhileItWrites() async throws {
        let folder = try transferFolder()
        let during = Mutex<[String]?>(nil)
        let scripted = ScriptedAuthServer { request in
            switch (request.method, request.path) {
            case ("GET", "/types/user.note"):
                return jsonReply(#"{"id":"user.note","fields":{"title":{"type":"string","label":"Title"}}}"#)
            case ("GET", "/items"):
                if request.query?.contains("cursor") == true {
                    during.withLock { $0 = try? FileManager.default.contentsOfDirectory(atPath: folder.path) }
                    return jsonReply(#"{"data":[\#(Self.note("n2", "Two"))],"next_cursor":null}"#)
                }
                return jsonReply(#"{"data":[\#(Self.note("n1", "One"))],"next_cursor":"p2"}"#)
            default: return jsonReply(404, "{}")
            }
        }
        let destination = folder.appendingPathComponent("notes.csv")
        let report = try await transferServer(scripted).exportItems(.type("user.note"), as: .csv, to: destination)

        #expect(report.records == 2)
        #expect(during.withLock { $0 } == [], "the first page was written, and the folder held nothing")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["notes.csv"])
        #expect(try String(contentsOf: destination, encoding: .utf8).contains("Two"))
    }

    @Test func leavesNoFileWhenTheTaskIsCanceledBetweenPages() async throws {
        let scripted = ScriptedAuthServer { request in
            switch request.path {
            case "/types/user.note":
                return jsonReply(#"{"id":"user.note","fields":{"title":{"type":"string"}}}"#)
            default: return .silence
            }
        }
        let folder = try transferFolder()
        let destination = folder.appendingPathComponent("notes.csv")
        let server = try transferServer(scripted)
        let task = Task { try await server.exportItems(.type("user.note"), as: .csv, to: destination) }
        while scripted.requests(to: "/items").isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        task.cancel()
        await #expect {
            _ = try await task.value
        } throws: { error in
            guard case .canceled = error as? MarfaError else { return false }
            return true
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func refusesANameThatIsNotOneSegmentAndADestinationThatIsNotAFile() async throws {
        let cellar = Cellar(rows: Self.cellarRows)
        let server = try cellar.server()
        let folder = try transferFolder()
        await #expect(throws: MarfaError.self) {
            _ = try await server.exportRows(
                of: "a/b", in: "wines", as: .csv, to: folder.appendingPathComponent("a.csv"))
        }
        await #expect(throws: MarfaError.self) {
            _ = try await server.exportItems(.view("v/../1"), as: .csv, to: folder.appendingPathComponent("a.csv"))
        }
        await #expect(throws: MarfaError.self) {
            _ = try await server.exportRows(
                of: Cellar.item, in: "wines", as: .csv, to: URL(string: "https://example.com/a.csv")!)
        }
        #expect(cellar.scripted.requests.isEmpty)
    }

    @Test(arguments: ["wines", "wines.numbers"])
    func refusesADestinationThatIsAFolderAndLeavesItWithItsContents(name: String) async throws {
        let cellar = Cellar(rows: Self.cellarRows)
        let server = try cellar.server()
        let folder = try transferFolder()
        let destination = folder.appendingPathComponent(name, isDirectory: true)
        let inside = destination.appendingPathComponent("Index/data.txt")
        try FileManager.default.createDirectory(
            at: inside.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: inside)

        for run in [
            { try await server.exportRows(of: Cellar.item, in: "wines", as: .csv, to: destination) },
            { try await server.exportItems(.type("user.note"), as: .csv, to: destination) },
        ] {
            await #expect {
                _ = try await run()
            } throws: { error in
                guard case .io(let message) = error as? MarfaError else { return false }
                return message == "\(name) is a folder, so the export was not written. Choose a file name."
            }
        }
        #expect(try String(contentsOf: inside, encoding: .utf8) == "keep")
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path) == ["Index"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [name])
        #expect(cellar.scripted.requests.isEmpty)
    }

    @Test func namesTheMissingFolderWhenTheDestinationsFolderDoesNotExist() async throws {
        let cellar = Cellar(rows: Self.cellarRows)
        let server = try cellar.server()
        let folder = try transferFolder()
        let destination = folder.appendingPathComponent("nowhere/x.csv")

        await #expect {
            _ = try await server.exportRows(of: Cellar.item, in: "wines", as: .csv, to: destination)
        } throws: { error in
            guard case .io(let message) = error as? MarfaError else { return false }
            return message == "the folder for x.csv does not exist, so the export was not written"
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        #expect(cellar.scripted.requests.isEmpty)
    }

    private static func note(_ id: String, _ title: String, type: String = "user.note", tags: [String] = [])
        -> String
    {
        let list = tags.map { "\"\($0)\"" }.joined(separator: ",")
        return
            #"{"item":{"id":"\#(id)","type":"\#(type)","occurred_at":"2026-01-02T03:04:05Z","properties":{"title":"\#(title)"}},"metadata":{"tags":[\#(list)]}}"#
    }

    // Pages are answered in order, by their cursors: the first has none.
    private static func notes(pages: [String], failing: Int? = nil) -> ScriptedAuthServer {
        ScriptedAuthServer { request in
            switch (request.method, request.path) {
            case ("GET", "/types/user.note"), ("GET", "/types/user.task"):
                return jsonReply(
                    #"{"id":"user.note","fields":{"title":{"type":"string","label":"Title"}}}"#)
            case ("GET", "/items"):
                let cursor = URLComponents(string: "?\(request.query ?? "")")?.queryItems?.first {
                    $0.name == "cursor"
                }?.value
                let page = cursor.flatMap { $0.dropFirst().first.flatMap { Int(String($0)) } } ?? 1
                guard page >= 1, page <= pages.count else { return jsonReply(404, "{}") }
                return jsonReply(page == pages.count ? (failing ?? 200) : 200, pages[page - 1])
            default: return jsonReply(404, #"{"error":{"code":"not_found","message":"no such route"}}"#)
            }
        }
    }
}
