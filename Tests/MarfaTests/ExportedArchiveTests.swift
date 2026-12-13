import Foundation
import Testing
import zlib

@testable import Marfa
@testable import MarfaAPI

private func gzip(_ bytes: Data) -> Data {
    var stream = z_stream()
    #expect(
        deflateInit2_(
            &stream, 6, Z_DEFLATED, 15 + 16, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
            == Z_OK)
    defer { deflateEnd(&stream) }
    var input = bytes
    var packed = Data()
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    input.withUnsafeMutableBytes { raw in
        stream.next_in = raw.bindMemory(to: Bytef.self).baseAddress
        stream.avail_in = UInt32(raw.count)
        var status: Int32 = Z_OK
        while status != Z_STREAM_END {
            buffer.withUnsafeMutableBufferPointer { out in
                stream.next_out = out.baseAddress
                stream.avail_out = UInt32(out.count)
                status = deflate(&stream, Z_FINISH)
            }
            packed.append(contentsOf: buffer[..<(buffer.count - Int(stream.avail_out))])
        }
    }
    return packed
}

private func tarEntry(_ name: String, _ body: Data) -> Data {
    var header = Data(count: 512)
    header.replaceSubrange(0..<name.utf8.count, with: Array(name.utf8))
    let size = String(body.count, radix: 8)
    header.replaceSubrange(124..<(124 + size.utf8.count), with: Array(size.utf8))
    return header + body + Data(count: (512 - body.count % 512) % 512)
}

private func archive(list: Data, manifest: String = "{\"version\":1}") -> Data {
    tarEntry("manifest.json", Data(manifest.utf8)) + tarEntry("files.ndjson.gz", list)
        + tarEntry("instance.ndjson.gz", gzip(Data())) + Data(count: 1024)
}

private func line(_ hash: String, _ state: String) -> String {
    "{\"hash\":\"sha256:\(hash)\",\"mime_type\":\"text/plain\",\"size_bytes\":3,\"state\":\"\(state)\"}\n"
}

private func withExport(
    _ tar: Data, _ body: @Sendable (Server, URL, ScriptedAuthServer) async throws -> Void
) async throws {
    let scripted = ScriptedAuthServer { _ in
        .raw(200, tar, headers: ownerContract.merging(["Content-Type": "application/x-tar"]) { $1 })
    }
    try await withOwnerServer(scripted) { server in
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("archive-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await body(server, folder.appendingPathComponent("export.tar"), scripted)
    }
}

private func beside(_ file: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path).sorted()
}

private func exported(_ tar: Data, _ check: @Sendable (ArchiveExport) -> Void) async throws {
    try await withExport(tar) { server, destination, _ in
        let answer = try await server.exportArchive(to: destination)
        #expect(try Data(contentsOf: answer.savedAt) == tar, "the archive is kept as it arrived")
        check(answer)
    }
}

@Suite(.timeLimit(.minutes(1)))
struct ExportedArchiveTests {
    @Test func aCompleteArchiveAndOneWithNoFilesReportNothingMissing() async throws {
        try await exported(archive(list: gzip(Data((line("aa", "carried") + line("bb", "carried")).utf8)))) {
            #expect($0.files == .complete && $0.missingFiles.isEmpty)
        }
        try await exported(archive(list: gzip(Data()))) { #expect($0.files == .complete) }
    }

    @Test func notCarriedAndLostFilesAreReportedOnceEachInOrderOfHash() async throws {
        let text =
            line("cc", "lost") + line("aa", "carried") + line("bb", "not_carried") + line("bb", "not_carried")
            + line("dd", "reshelved")
        try await exported(archive(list: gzip(Data(text.utf8)))) { answer in
            #expect(
                answer.missingFiles == [
                    .init(hash: "sha256:bb", reason: .notCarried), .init(hash: "sha256:cc", reason: .lost),
                    .init(hash: "sha256:dd", reason: .other("reshelved")),
                ])
            #expect(answer.files == .lacking(answer.missingFiles))
        }
    }

    @Test func aLastLineWithoutANewlineCounts() async throws {
        let text = line("aa", "carried") + String(line("bb", "lost").dropLast())
        try await exported(archive(list: gzip(Data(text.utf8)))) {
            #expect($0.missingFiles == [.init(hash: "sha256:bb", reason: .lost)])
        }
    }

    @Test func aLargeListIsReadInChunksAndAMissingFileAmongThemIsFound() async throws {
        var text = ""
        for index in 0..<120_000 {
            text += line(String(format: "%064x", index), index == 99_999 ? "lost" : "carried")
        }
        try await exported(archive(list: gzip(Data(text.utf8)))) {
            #expect($0.missingFiles == [.init(hash: "sha256:" + String(format: "%064x", 99_999), reason: .lost)])
        }
    }

    @Test func anIndexThatCannotBeReadIsReportedAndTheArchiveKept() async throws {
        let good = Data((line("aa", "not_carried")).utf8)
        let cases: [(String, Data)] = [
            ("a line that is not JSON", archive(list: gzip(good + Data("not json\n".utf8)))),
            ("a line with no state", archive(list: gzip(good + Data("{\"hash\":\"sha256:bb\"}\n".utf8)))),
            ("a blank line", archive(list: gzip(good + Data("\n".utf8) + good))),
            ("a line past 64 KiB", archive(list: gzip(Data(String(repeating: "x", count: 70_000).utf8)))),
            ("a list that is not gzip", archive(list: Data("{\"hash\":\"sha256:aa\"}\n".utf8))),
            ("a list cut short", archive(list: gzip(good).dropLast(12))),
            ("a manifest that is not an object", archive(list: gzip(good), manifest: "[1]")),
            ("an archive with no list", tarEntry("manifest.json", Data("{}".utf8)) + Data(count: 1024)),
            ("a file that is only the tar end", Data(count: 1024)),
        ]
        for (what, tar) in cases {
            try await exported(tar) { #expect($0.files == .unreadable && $0.missingFiles.isEmpty, "\(what)") }
        }
    }

    @Test func anArchiveThatLacksFilesOrCannotBeReadNeverReplacesAnEarlierBackup() async throws {
        let lacking = archive(list: gzip(Data((line("aa", "carried") + line("bb", "not_carried")).utf8)))
        let unreadable = archive(list: gzip(Data("not json\n".utf8)))
        for (what, tar, files) in [
            ("lacking", lacking, ArchiveFileCheck.lacking([.init(hash: "sha256:bb", reason: .notCarried)])),
            ("unreadable", unreadable, .unreadable),
        ] {
            try await withExport(tar) { server, destination, _ in
                let backup = Data("the last complete backup".utf8)
                try backup.write(to: destination)
                let incomplete = URL(fileURLWithPath: destination.path + ".incomplete")
                try Data("an earlier incomplete archive".utf8).write(to: incomplete)
                let answer = try await server.exportArchive(to: destination)
                #expect(answer.files == files, "\(what)")
                #expect(try Data(contentsOf: destination) == backup, "\(what): the backup is as it was")
                #expect(answer.savedAt == incomplete.standardizedFileURL, "\(what)")
                #expect(try Data(contentsOf: incomplete) == tar, "\(what): the new bytes replace the earlier one")
                #expect(try beside(destination) == ["export.tar", "export.tar.incomplete"], "\(what)")
            }
        }
    }

    @Test func anIncompleteArchiveWhereNothingWasLeavesNoFileAtTheDestination() async throws {
        let lacking = archive(list: gzip(Data(line("bb", "lost").utf8)))
        try await withExport(lacking) { server, destination, _ in
            let answer = try await server.exportArchive(to: destination)
            #expect(!FileManager.default.fileExists(atPath: destination.path))
            #expect(try Data(contentsOf: answer.savedAt) == lacking)
            #expect(try beside(destination) == ["export.tar.incomplete"])
        }
    }

    @Test func aCompleteArchiveReplacesTheDestinationAndLeavesAnEarlierIncompleteAlone() async throws {
        let whole = archive(list: gzip(Data(line("aa", "carried").utf8)))
        try await withExport(whole) { server, destination, _ in
            try Data("an earlier backup".utf8).write(to: destination)
            let incomplete = URL(fileURLWithPath: destination.path + ".incomplete")
            try Data("an earlier incomplete archive".utf8).write(to: incomplete)
            let answer = try await server.exportArchive(to: destination)
            #expect(answer.files == .complete && answer.savedAt == destination.standardizedFileURL)
            #expect(try Data(contentsOf: destination) == whole)
            #expect(try Data(contentsOf: incomplete) == Data("an earlier incomplete archive".utf8))
        }
    }

    @Test func anIncompleteArchiveStaysInATemporaryFileWhenTheIncompleteNameCannotBeTaken() async throws {
        let lacking = archive(list: gzip(Data(line("bb", "not_carried").utf8)))
        try await withExport(lacking) { server, destination, _ in
            let backup = Data("the last complete backup".utf8)
            try backup.write(to: destination)
            let folder = URL(fileURLWithPath: destination.path + ".incomplete")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let answer = try await server.exportArchive(to: destination)
            #expect(try Data(contentsOf: destination) == backup)
            #expect(answer.savedAt != folder.standardizedFileURL)
            #expect(try Data(contentsOf: answer.savedAt) == lacking)
            try? FileManager.default.removeItem(at: answer.savedAt.deletingLastPathComponent())
        }
    }

    // The command line's export has no way to leave files out, so this follows its rule for an archive that names a
    // file as `not_carried`, whatever the reason: the archive lacks it and goes to `.incomplete`.
    @Test func anArchiveExportedWithoutFilesNamesEveryFileNotCarriedAndIsKeptApart() async throws {
        let list = line("aa", "not_carried") + line("bb", "not_carried")
        let tar = archive(list: gzip(Data(list.utf8)))
        try await withExport(tar) { server, destination, scripted in
            let answer = try await server.exportArchive(to: destination, includingFiles: false)
            #expect(scripted.requests.last?.query?.contains("files=false") == true)
            #expect(
                answer.missingFiles == [
                    .init(hash: "sha256:aa", reason: .notCarried), .init(hash: "sha256:bb", reason: .notCarried),
                ])
            #expect(!FileManager.default.fileExists(atPath: destination.path))
            #expect(try Data(contentsOf: answer.savedAt) == tar)
            #expect(answer.savedAt.lastPathComponent == destination.lastPathComponent + ".incomplete")
        }
    }
}
