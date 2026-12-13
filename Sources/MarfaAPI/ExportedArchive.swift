import Foundation
import zlib

/// A file an exported archive names but carries no bytes of.
public struct ArchiveMissingFile: Sendable, Hashable {
    public enum Reason: Sendable, Hashable {
        /// The server held no whole copy of the file, or the key that asked could not read it.
        case notCarried
        /// A file of a backup that no attached store gave whole.
        case lost
        /// A state this build does not know, as the archive names it.
        case other(String)
    }

    /// The file's hash, `sha256:` and hex.
    public let hash: String
    public let reason: Reason
}

/// What an exported archive's file list says about the files' bytes.
public enum ArchiveFileCheck: Sendable, Hashable {
    /// The export was not an archive, so there is no file list.
    case noFileList
    /// Every file the archive names has its bytes in it.
    case complete
    /// The archive lacks the bytes of these files, each once, in order of hash.
    case lacking([ArchiveMissingFile])
    /// The archive's file list could not be read, so it cannot be said what it lacks.
    case unreadable
}

/// What ``Server/exportArchive(to:format:filter:includingFiles:timeout:)`` wrote.
public struct ArchiveExport: Sendable, Hashable {
    public let byteCount: Int64
    public let files: ArchiveFileCheck
    /// The file that holds the export: the destination, or, for an archive that lacks files' bytes or whose file list
    /// cannot be read, where it was kept apart (see ``Server/exportArchive(to:format:filter:includingFiles:timeout:)``).
    public let savedAt: URL

    /// The files whose bytes the archive lacks; empty unless ``files`` is ``ArchiveFileCheck/lacking(_:)``.
    public var missingFiles: [ArchiveMissingFile] {
        if case .lacking(let missing) = files { missing } else { [] }
    }
}

// Reads the first two entries of the tar, `manifest.json` and `files.ndjson.gz`, the way the command line's export tap
// does, so a file counts as lacking whenever its state is not `carried`. The list is inflated in chunks and never held
// whole.
enum ArchiveFileIndex {
    private struct Unreadable: Error {}
    private struct Line: Decodable {
        let hash: String
        let state: String
    }

    private static let block = 512
    private static let lineCap = 64 * 1024
    private static let manifestCap = 64 * 1024 * 1024

    static func check(_ archive: URL) -> ArchiveFileCheck {
        do {
            let file = try FileHandle(forReadingFrom: archive)
            defer { try? file.close() }
            return try scan(file)
        } catch {
            return .unreadable
        }
    }

    private static func scan(_ file: FileHandle) throws -> ArchiveFileCheck {
        let manifest = try header(of: file, at: 0, named: "manifest.json")
        guard manifest.size <= manifestCap, let body = try file.read(upToCount: Int(manifest.size)),
            body.count == Int(manifest.size),
            try JSONSerialization.jsonObject(with: body) is [String: Any]
        else { throw Unreadable() }
        let list = try header(of: file, at: manifest.next, named: "files.ndjson.gz")

        let inflater = try Inflater()
        var lines = Lines()
        var finished = false
        var left = list.size
        while left > 0, !finished {
            guard let chunk = try file.read(upToCount: Int(min(left, 64 * 1024))), !chunk.isEmpty else {
                throw Unreadable()
            }
            left -= UInt64(chunk.count)
            finished = try inflater.feed(chunk) { try lines.add($0) }
        }
        guard finished else { throw Unreadable() }
        try lines.finish()
        let missing = lines.missing.sorted { $0.hash < $1.hash }
        return missing.isEmpty ? .complete : .lacking(missing)
    }

    private static func header(of file: FileHandle, at offset: UInt64, named name: String) throws -> (
        size: UInt64, next: UInt64
    ) {
        try file.seek(toOffset: offset)
        guard let bytes = try file.read(upToCount: block), bytes.count == block else { throw Unreadable() }
        let title = bytes.prefix(100).prefix { $0 != 0 }
        let field = String(decoding: bytes[124..<136], as: UTF8.self).trimmingCharacters(in: ["\0", " "])
        guard String(decoding: title, as: UTF8.self) == name, let size = UInt64(field, radix: 8) else {
            throw Unreadable()
        }
        let padded = (size + UInt64(block) - 1) / UInt64(block) * UInt64(block)
        return (size, offset + UInt64(block) + padded)
    }

    private struct Lines {
        var missing: [ArchiveMissingFile] = []
        private var seen: Set<String> = []
        private var pending = Data()
        private let decoder = JSONDecoder()

        mutating func add(_ bytes: UnsafeBufferPointer<UInt8>) throws {
            var rest = bytes[...]
            while let end = rest.firstIndex(of: 0x0A) {
                pending.append(contentsOf: rest[..<end])
                try take()
                rest = rest[(end + 1)...]
            }
            pending.append(contentsOf: rest)
            guard pending.count <= ArchiveFileIndex.lineCap else { throw Unreadable() }
        }

        mutating func finish() throws {
            if !pending.isEmpty { try take() }
        }

        private mutating func take() throws {
            let line = try decoder.decode(Line.self, from: pending)
            pending.removeAll(keepingCapacity: true)
            guard line.state != "carried", seen.insert(line.hash).inserted else { return }
            let reason: ArchiveMissingFile.Reason =
                switch line.state {
                case "not_carried": .notCarried
                case "lost": .lost
                default: .other(line.state)
                }
            missing.append(ArchiveMissingFile(hash: line.hash, reason: reason))
        }
    }

    private final class Inflater {
        private var stream = z_stream()
        private var output = [UInt8](repeating: 0, count: 64 * 1024)

        // 15 + 16 reads a gzip header and checks its trailer.
        init() throws {
            guard inflateInit2_(&stream, 15 + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
                throw Unreadable()
            }
        }

        deinit { inflateEnd(&stream) }

        // True once the gzip member has ended.
        func feed(_ input: Data, _ emit: (UnsafeBufferPointer<UInt8>) throws -> Void) throws -> Bool {
            var input = input
            return try input.withUnsafeMutableBytes { raw -> Bool in
                stream.next_in = raw.bindMemory(to: Bytef.self).baseAddress
                stream.avail_in = UInt32(raw.count)
                while true {
                    let status = output.withUnsafeMutableBufferPointer { buffer -> Int32 in
                        stream.next_out = buffer.baseAddress
                        stream.avail_out = UInt32(buffer.count)
                        return inflate(&stream, Z_NO_FLUSH)
                    }
                    let produced = output.count - Int(stream.avail_out)
                    if produced > 0 {
                        try output.withUnsafeBufferPointer { try emit(.init(rebasing: $0[..<produced])) }
                    }
                    switch status {
                    case Z_STREAM_END: return true
                    case Z_OK, Z_BUF_ERROR: if stream.avail_out != 0 && stream.avail_in == 0 { return false }
                    default: throw Unreadable()
                    }
                }
            }
        }
    }
}
