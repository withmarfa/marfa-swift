#if os(macOS)
import Foundation

protocol ScriptFetcher: Sendable {
    /// The script's text, or a reason a person can read when it cannot be fetched.
    func fetch(_ address: URL, timeLimit: Duration) async -> Result<Data, FetchFailure>
}

struct FetchFailure: Error, Sendable, Hashable {
    let reason: String
    let canceled: Bool
}

struct DownloadedScripts: ScriptFetcher {
    func fetch(_ address: URL, timeLimit: Duration) async -> Result<Data, FetchFailure> {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = timeLimit.seconds
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(from: address)
        } catch let error as URLError where error.code == .cancelled {
            return .failure(FetchFailure(reason: "The download was canceled.", canceled: true))
        } catch is CancellationError {
            return .failure(FetchFailure(reason: "The download was canceled.", canceled: true))
        } catch {
            return .failure(
                FetchFailure(
                    reason: "\(address.absoluteString) could not be downloaded: \(error.localizedDescription)",
                    canceled: false))
        }
        guard let status = (response as? HTTPURLResponse)?.statusCode, status == 200 else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            return .failure(
                FetchFailure(reason: "\(address.absoluteString) answered \(status), not the script.", canceled: false))
        }
        return .success(data)
    }
}

/// A folder only this account can read, removed when the value is dropped.
final class PrivateFolder: Sendable {
    let url: URL

    init() throws {
        var template = Array(
            FileManager.default.temporaryDirectory.appending(path: "marfa-install.XXXXXX").path(percentEncoded: false)
                .utf8CString)
        guard let made = mkdtemp(&template) else {
            throw CocoaError(.fileWriteUnknown)
        }
        url = URL(filePath: String(cString: made), directoryHint: .isDirectory)
    }

    func write(_ data: Data, named name: String) throws -> URL {
        let file = url.appending(path: name, directoryHint: .notDirectory)
        guard
            FileManager.default.createFile(
                atPath: file.plainPath, contents: data, attributes: [.posixPermissions: 0o600])
        else { throw CocoaError(.fileWriteUnknown) }
        return file
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }
}
#endif
