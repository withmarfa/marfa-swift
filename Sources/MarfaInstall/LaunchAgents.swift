#if os(macOS)
import Darwin
import Foundation

// Reads the LaunchAgents `marfa server install` writes the way the command line reads them back (`registered.rs`):
// the strings of `ProgramArguments`, which are `<marfa> server … --dir <folder>`.
struct ServerAgent: Hashable {
    let label: String
    let marfa: String
    let folder: String

    static let prefix = "so.marfa.server."

    static func file(named name: String, in folder: URL) -> URL {
        folder.appending(path: "\(prefix)\(name).plist", directoryHint: .notDirectory)
    }

    static func all(in folder: URL) -> [ServerAgent] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.plainPath)) ?? []
        return names.filter { $0.hasPrefix(prefix) && $0.hasSuffix(".plist") }.sorted().compactMap { name in
            let file = folder.appending(path: name, directoryHint: .notDirectory)
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
            return read(text, label: String(name.dropLast(".plist".count)))
        }
    }

    static func read(_ text: String, label: String) -> ServerAgent? {
        guard let start = text.range(of: "<key>ProgramArguments</key>"),
            let end = text.range(of: "</array>", range: start.upperBound..<text.endIndex)
        else { return nil }
        var rest = text[start.upperBound..<end.lowerBound]
        var strings: [String] = []
        while let open = rest.range(of: "<string>") {
            guard let close = rest.range(of: "</string>", range: open.upperBound..<rest.endIndex) else { return nil }
            strings.append(unxml(String(rest[open.upperBound..<close.lowerBound])))
            rest = rest[close.upperBound...]
        }
        guard let marfa = strings.first, strings.contains("server"), let dir = strings.firstIndex(of: "--dir"),
            dir + 1 < strings.count, strings[dir + 1].hasPrefix("/")
        else { return nil }
        return ServerAgent(label: label, marfa: marfa, folder: strings[dir + 1])
    }

    // `marfa server run` starts the `marfa-server` beside the real path of the `marfa` it runs as (`native.rs`).
    var programsFolder: String {
        let real = realPath(marfa) ?? marfa
        return realPath((real as NSString).deletingLastPathComponent) ?? (real as NSString).deletingLastPathComponent
    }

    private static func unxml(_ text: String) -> String {
        text.replacing("&lt;", with: "<").replacing("&gt;", with: ">").replacing("&amp;", with: "&")
    }
}

func realPath(_ path: String) -> String? {
    guard let resolved = Darwin.realpath(path, nil) else { return nil }
    defer { free(resolved) }
    return String(cString: resolved)
}
#endif
