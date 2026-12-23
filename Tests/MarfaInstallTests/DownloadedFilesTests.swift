#if os(macOS)
import Foundation
import Marfa
import Synchronization
import Testing

@testable import MarfaInstall

private enum Answer: Sendable {
    case file(Data, length: Bool)
    case status(Int, [String: String] = [:])
    case redirect(URL)
    case fails
}

// Each test answers on a host of its own, so tests that run at once never read each other's answers.
private let answers = Mutex<[String: @Sendable (URLRequest) -> Answer]>([:])

private final class StubbedNetwork: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let client, let url = request.url,
            let answer = answers.withLock({ $0[url.host() ?? ""] })?(request)
        else { return }
        func respond(_ status: Int, _ headers: [String: String] = [:]) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)
                ?? HTTPURLResponse()
        }
        switch answer {
        case .file(let data, let length):
            let headers = length ? ["Content-Length": String(data.count)] : [:]
            client.urlProtocol(self, didReceive: respond(200, headers), cacheStoragePolicy: .notAllowed)
            client.urlProtocol(self, didLoad: data)
            client.urlProtocolDidFinishLoading(self)
        case .status(let status, let headers):
            client.urlProtocol(self, didReceive: respond(status, headers), cacheStoragePolicy: .notAllowed)
            client.urlProtocolDidFinishLoading(self)
        case .redirect(let target):
            var redirected = request
            redirected.url = target
            client.urlProtocol(
                self, wasRedirectedTo: redirected, redirectResponse: respond(302, ["Location": target.absoluteString]))
        case .fails:
            client.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        }
    }
}

private func stubbed(_ answer: @escaping @Sendable (URLRequest) -> Answer) -> (DownloadedFiles, URL) {
    let host = "\(UUID().uuidString.lowercased()).test"
    answers.withLock { $0[host] = answer }
    let fetcher = DownloadedFiles(configure: { $0.protocolClasses = [StubbedNetwork.self] })
    return (fetcher, URL(string: "https://\(host)/withmarfa/marfa/releases/latest")!)
}

@Suite(.timeLimit(.minutes(1)))
struct DownloadedFilesTests {
    @Test func aFileIsFetchedThroughGitHubsRedirect() async throws {
        let body = Data("#!/bin/sh\n".utf8)
        let (fetcher, address) = stubbed { request in
            request.url?.path() == "/asset"
                ? .file(body, length: true) : .redirect(URL(string: "https://\(request.url!.host()!)/asset")!)
        }
        #expect(try await fetcher.fetch(address, limit: 1024, timeLimit: .seconds(10)).get() == body)
    }

    @Test(arguments: [true, false])
    func aFileLargerThanItsCapIsRefusedWithOrWithoutItsLength(_ length: Bool) async throws {
        let (fetcher, address) = stubbed { _ in .file(Data(repeating: 7, count: 1025), length: length) }
        let fetched = await fetcher.fetch(address, limit: 1024, timeLimit: .seconds(10))
        #expect(throws: FetchFailure.self) { try fetched.get() }
        #expect(fetched.failure?.cause == .tooLarge)
        let (exact, at) = stubbed { _ in .file(Data(repeating: 7, count: 1024), length: length) }
        #expect(try await exact.fetch(at, limit: 1024, timeLimit: .seconds(10)).get().count == 1024)
    }

    @Test func aStatusOtherThan200SaysWhich() async throws {
        let (fetcher, address) = stubbed { _ in .status(404) }
        let failure = await fetcher.fetch(address, limit: 1024, timeLimit: .seconds(10)).failure
        #expect(failure == FetchFailure(cause: .status(404), reason: "\(address.absoluteString) answered 404."))
    }

    @Test func aBusyServersRetryAfterIsKeptAsSecondsOrFromADate() async throws {
        for (retryAfter, seconds) in [("7", 7), ("Wed, 23 Dec 2026 10:00:09 GMT", 9)] {
            let headers = ["Retry-After": retryAfter, "Date": "Wed, 23 Dec 2026 10:00:00 GMT"]
            let (fetcher, address) = stubbed { _ in .status(429, headers) }
            let failure = await fetcher.fetch(address, limit: 1024, timeLimit: .seconds(10)).failure
            #expect(failure?.retryAfter == .seconds(seconds), "\(retryAfter)")
        }
    }

    @Test func aNetworkThatFailsIsUnreachable() async throws {
        let (fetcher, address) = stubbed { _ in .fails }
        #expect(await fetcher.fetch(address, limit: 1024, timeLimit: .seconds(10)).failure?.cause == .unreachable)
        #expect(await fetcher.destination(of: address, timeLimit: .seconds(10)).failure?.cause == .unreachable)
    }

    @Test func theNewestReleaseIsWhereAHeadRequestEndsUp() async throws {
        let methods = Mutex<[String]>([])
        let (fetcher, address) = stubbed { request in
            methods.withLock { $0.append(request.httpMethod ?? "") }
            let host = request.url!.host()!
            return request.url?.path() == "/withmarfa/marfa/releases/latest"
                ? .redirect(URL(string: "https://\(host)/withmarfa/marfa/releases/tag/v0.0.155")!)
                : .file(Data(), length: true)
        }
        let destination = try await fetcher.destination(of: address, timeLimit: .seconds(10)).get()
        #expect(destination.path() == "/withmarfa/marfa/releases/tag/v0.0.155")
        #expect(methods.withLock { $0 } == ["HEAD", "HEAD"])
    }
}

extension Result {
    fileprivate var failure: Failure? {
        if case .failure(let failure) = self { failure } else { nil }
    }
}
#endif
