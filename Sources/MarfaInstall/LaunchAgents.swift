#if os(macOS)
import Darwin
import Foundation

// Reads the LaunchAgents `marfa server install` writes the way the command line reads them back (`registered.rs`):
// the strings of `ProgramArguments`, which are `<marfa> server … --dir <folder>`, or the same after the launcher at
// `Library/Application Support/Marfa/marfa` (`launcher.rs`). An install made before the launcher keeps the first form.
struct ServerAgent: Hashable {
    let label: String
    let marfa: String
    let folder: String
    // A Docker install's LaunchAgent runs `server start`.
    let isNative: Bool

    var name: String { String(label.dropFirst(Self.prefix.count)) }

    static let prefix = "so.marfa.server."

    static func file(named name: String, in folder: URL) -> URL {
        folder.appending(path: "\(prefix)\(name).plist", directoryHint: .notDirectory)
    }

    static func named(_ name: String, in folder: URL) -> ServerAgent? {
        (try? Data(contentsOf: file(named: name, in: folder))).flatMap { read($0, label: prefix + name) }
    }

    /// The server LaunchAgents in `folder`, and the labels of those that could not be read; `nil` when `folder`
    /// exists but cannot be listed.
    static func all(in folder: URL) -> (read: [ServerAgent], unreadable: [String])? {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: folder.plainPath)
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return ([], [])
        } catch {
            return nil
        }
        var read: [ServerAgent] = []
        var unreadable: [String] = []
        for name in names.sorted() where name.hasPrefix(prefix) && name.hasSuffix(".plist") {
            let label = String(name.dropLast(".plist".count))
            let file = folder.appending(path: name, directoryHint: .notDirectory)
            if let data = try? Data(contentsOf: file), let agent = self.read(data, label: label) {
                read.append(agent)
            } else {
                unreadable.append(label)
            }
        }
        return (read, unreadable)
    }

    // XML or binary: launchd runs either.
    static func read(_ data: Data, label: String) -> ServerAgent? {
        guard
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
            let written = plist["ProgramArguments"] as? [String]
        else { return nil }
        let strings = startedByLauncher(written) ? Array(written.dropFirst()) : written
        guard
            let marfa = strings.first, strings.contains("server"), let dir = strings.firstIndex(of: "--dir"),
            dir + 1 < strings.count, strings[dir + 1].hasPrefix("/")
        else { return nil }
        return ServerAgent(label: label, marfa: marfa, folder: strings[dir + 1], isNative: strings.contains("run"))
    }

    private static func startedByLauncher(_ strings: [String]) -> Bool {
        guard let first = strings.first else { return false }
        return (first as NSString).pathComponents.suffix(4) == ["Library", "Application Support", "Marfa", "marfa"]
    }
}

// `marfa server run` starts the `marfa-server` beside the real path of the `marfa` it runs as (`native.rs`).
func programsFolder(of marfa: String) -> String {
    let folder = ((realPath(marfa) ?? marfa) as NSString).deletingLastPathComponent
    return realPath(folder) ?? folder
}

func realPath(_ path: String) -> String? {
    guard let resolved = Darwin.realpath(path, nil) else { return nil }
    defer { free(resolved) }
    return String(cString: resolved)
}
#endif
