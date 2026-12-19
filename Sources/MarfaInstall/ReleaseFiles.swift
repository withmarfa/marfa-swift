#if os(macOS)
import CryptoKit
import Foundation

enum ReleaseRepository: Sendable {
    case marfa
    case plugins

    var path: String {
        switch self {
        case .marfa: "/withmarfa/marfa"
        case .plugins: "/withmarfa/plugins"
        }
    }

    var latest: URL { Self.github("\(path)/releases/latest") }

    func file(_ name: String, of release: String) -> URL {
        Self.github("\(path)/releases/download/v\(release)/\(name)")
    }

    func release(at destination: URL) -> String? {
        let tag = "\(path)/releases/tag/v"
        let path = destination.path(percentEncoded: false)
        guard path.hasPrefix(tag) else { return nil }
        let release = String(path.dropFirst(tag.count))
        return isRelease(release) ? release : nil
    }

    func named(_ release: String) -> String {
        switch self {
        case .marfa: "Marfa release \(release)"
        case .plugins: "connector host release \(release)"
        }
    }

    func checksums(_ release: String) -> String {
        switch self {
        case .marfa: "marfa-\(release)-checksums.txt"
        case .plugins: "checksums.txt"
        }
    }

    func proof(_ release: String) -> String {
        switch self {
        case .marfa: "marfa-\(release)-checksums.txt.sigstore.json"
        case .plugins: "attestation.sigstore.json"
        }
    }

    func installScript(_ release: String) -> String {
        switch self {
        case .marfa: "marfa-\(release)-install.sh"
        case .plugins: "install-host.sh"
        }
    }

    // Connector host releases before 0.0.43 publish an install script but no proof of who made it. Marfa's
    // releases before the first that publishes its install script are refused by `noInstallScript`.
    func publishesItsProof(_ release: String) -> Bool {
        switch self {
        case .marfa: true
        case .plugins: !precedes(release, "0.0.43")
        }
    }

    private static func github(_ path: String) -> URL {
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = "github.com"
        parts.path = path
        return parts.url ?? URL(filePath: path)
    }
}

// The rule both install scripts hold a release to.
func isRelease(_ text: String) -> Bool {
    !text.isEmpty && text.unicodeScalars.allSatisfy { $0 == "." || ("0"..."9").contains($0) } && !text.hasPrefix(".")
        && !text.hasSuffix(".") && !text.contains("..")
}

// Whether release `a` comes before release `b`, both as `isRelease` reads them.
func precedes(_ a: String, _ b: String) -> Bool {
    let (left, right) = (a.split(separator: "."), b.split(separator: "."))
    for (x, y) in zip(left, right) {
        let (x, y) = (x.drop { $0 == "0" }, y.drop { $0 == "0" })
        if x != y { return x.count != y.count ? x.count < y.count : x < y }
    }
    return left.count < right.count
}

struct FileDigest: Sendable, Hashable {
    let name: String
    let sha256: String
}

extension FileDigest {
    init(name: String, of data: Data) {
        self.init(name: name, sha256: sha256Hex(of: data))
    }
}

func sha256Hex(of data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

struct ProofRefusal: Error, Sendable, Hashable {
    let reason: String
}

protocol ProofChecker: Sendable {
    func provenFiles(_ repository: ReleaseRepository, release: String, bundle: Data, covering file: FileDigest)
        throws(ProofRefusal) -> [FileDigest]
}

// Each line `sha256sum` wrote for `name`, read as `install.sh` reads it: the second field names the file.
func listedDigests(of name: String, in checksums: Data) -> [String] {
    String(decoding: checksums, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap { line in
        let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
        return fields.count > 1 && fields[1] == name ? String(fields[0]) : nil
    }
}

extension LocalMarfa {
    func release(of repository: ReleaseRepository, configured: String?) async throws(InstallFailure) -> String {
        let release = try await named(repository, configured: configured)
        guard repository.publishesItsProof(release) else { throw .noInstallScript(repository, release) }
        return release
    }

    private func named(_ repository: ReleaseRepository, configured: String?) async throws(InstallFailure) -> String {
        if let configured {
            guard isRelease(configured) else {
                throw InstallFailure(
                    stage: .downloading, kind: .refused, reason: "'\(configured)' is not a release such as 0.0.70.")
            }
            return configured
        }
        switch await fetcher.destination(of: repository.latest, timeLimit: limits.fetch) {
        case .failure(let failure):
            throw .downloading(failure)
        case .success(let destination):
            guard let release = repository.release(at: destination) else {
                throw InstallFailure(
                    stage: .downloading, kind: .network,
                    reason: "GitHub named \(destination.absoluteString) as the newest release, which is not a release.")
            }
            return release
        }
    }

    func download(_ name: String, of release: String, from repository: ReleaseRepository, limit: Int)
        async throws(InstallFailure) -> Data
    {
        switch await fetcher.fetch(repository.file(name, of: release), limit: limit, timeLimit: limits.fetch) {
        case .failure(let failure): throw .downloading(failure)
        case .success(let data): return data
        }
    }

    func installScript(of release: String, from repository: ReleaseRepository) async throws(InstallFailure) -> Data {
        let address = repository.file(repository.installScript(release), of: release)
        switch await fetcher.fetch(address, limit: limits.scriptBytes, timeLimit: limits.fetch) {
        case .failure(let failure) where failure.cause == .status(404):
            throw .noInstallScript(repository, release)
        case .failure(let failure):
            throw .downloading(failure)
        case .success(let script):
            guard script.starts(with: Data("#!".utf8)) else {
                throw InstallFailure(
                    stage: .downloading, kind: .network,
                    reason: "\(address.absoluteString) answered with something other than a script.")
            }
            return script
        }
    }

    // `nil` when the proof cannot be fetched and the configuration lets the install go on without it.
    func proof(of release: String, from repository: ReleaseRepository, warn: (String) -> Void)
        async throws(InstallFailure) -> Data?
    {
        let address = repository.file(repository.proof(release), of: release)
        switch await fetcher.fetch(address, limit: limits.proofBytes, timeLimit: limits.fetch) {
        case .success(let bundle):
            return bundle
        case .failure(let failure):
            switch failure.cause {
            case .canceled:
                throw .downloading(failure)
            case .unreachable, .status(408), .status(429), .status(500...599):
                let why = "The proof of who made \(repository.named(release)) could not be fetched"
                guard !configuration.requireReleaseProof else {
                    throw InstallFailure(
                        stage: .downloading, kind: .proofUnavailable,
                        reason: "\(why), so nothing was installed. \(failure.reason)")
                }
                let checked =
                    switch repository {
                    case .marfa: "checked only against the release's own checksum file"
                    case .plugins: "unchecked"
                    }
                warn("\(why), so its install script runs \(checked). \(failure.reason)")
                return nil
            case .status, .tooLarge:
                throw InstallFailure(
                    stage: .downloading, kind: .proofFailed,
                    reason: "\(capitalized(repository.named(release))) has no proof of who made it that can be "
                        + "checked, so nothing was installed. \(failure.reason)")
            }
        }
    }

    func provenFiles(_ bundle: Data, of release: String, from repository: ReleaseRepository, covering file: FileDigest)
        throws(InstallFailure) -> [FileDigest]
    {
        do {
            return try checker.provenFiles(repository, release: release, bundle: bundle, covering: file)
        } catch {
            throw InstallFailure(
                stage: .downloading, kind: .proofFailed,
                reason: "\(error.reason) Nothing was installed.")
        }
    }
}

extension InstallFailure {
    static func noInstallScript(_ repository: ReleaseRepository, _ release: String) -> InstallFailure {
        InstallFailure(
            stage: .downloading, kind: .refused,
            reason: "\(capitalized(repository.named(release))) has no install script an app can check, so nothing "
                + "was installed.")
    }

    static func scriptMismatch(_ repository: ReleaseRepository, _ release: String, against: String) -> InstallFailure {
        InstallFailure(
            stage: .downloading, kind: .proofFailed,
            reason: "\(repository.installScript(release)) does not match \(against) of \(repository.named(release)), "
                + "so nothing was installed.")
    }
}

private func capitalized(_ text: String) -> String {
    text.prefix(1).uppercased() + text.dropFirst()
}
#endif
