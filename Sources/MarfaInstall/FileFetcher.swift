#if os(macOS)
import Foundation

protocol FileFetcher: Sendable {
    func fetch(_ address: URL, limit: Int, timeLimit: Duration) async -> Result<Data, FetchFailure>
    func destination(of address: URL, timeLimit: Duration) async -> Result<URL, FetchFailure>
}

struct FetchFailure: Error, Sendable, Hashable {
    enum Cause: Sendable, Hashable {
        case canceled
        case unreachable
        case status(Int)
        case tooLarge
    }

    let cause: Cause
    let reason: String
}

struct DownloadedFiles: FileFetcher {
    var configure: @Sendable (URLSessionConfiguration) -> Void = { _ in }

    func fetch(_ address: URL, limit: Int, timeLimit: Duration) async -> Result<Data, FetchFailure> {
        let session = session(timeLimit)
        defer { session.invalidateAndCancel() }
        let tooLarge = FetchFailure(
            cause: .tooLarge, reason: "\(address.absoluteString) is larger than \(limit) bytes, so it was not used.")
        do {
            let (bytes, response) = try await session.bytes(from: address)
            if let failure = Self.failure(response, address) { return .failure(failure) }
            guard response.expectedContentLength <= Int64(limit) else { return .failure(tooLarge) }
            var data = Data()
            for try await byte in bytes {
                guard data.count < limit else { return .failure(tooLarge) }
                data.append(byte)
            }
            return .success(data)
        } catch {
            return .failure(Self.failure(error, address))
        }
    }

    func destination(of address: URL, timeLimit: Duration) async -> Result<URL, FetchFailure> {
        let session = session(timeLimit)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: address)
        request.httpMethod = "HEAD"
        do {
            let (_, response) = try await session.data(for: request)
            if let failure = Self.failure(response, address) { return .failure(failure) }
            return .success(response.url ?? address)
        } catch {
            return .failure(Self.failure(error, address))
        }
    }

    private func session(_ timeLimit: Duration) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = timeLimit.seconds
        configuration.urlCache = nil
        configure(configuration)
        return URLSession(configuration: configuration)
    }

    private static func failure(_ response: URLResponse, _ address: URL) -> FetchFailure? {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status != 200 else { return nil }
        return FetchFailure(cause: .status(status), reason: "\(address.absoluteString) answered \(status).")
    }

    private static func failure(_ error: any Error, _ address: URL) -> FetchFailure {
        if error is CancellationError || (error as? URLError)?.code == .cancelled {
            return FetchFailure(cause: .canceled, reason: "The download was canceled.")
        }
        return FetchFailure(
            cause: .unreachable,
            reason: "\(address.absoluteString) could not be downloaded: \(error.localizedDescription)")
    }
}

extension InstallFailure {
    static func downloading(_ failure: FetchFailure) -> InstallFailure {
        InstallFailure(
            stage: .downloading, kind: failure.cause == .canceled ? .canceled : .network, reason: failure.reason)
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
