#if os(macOS)
import Foundation

/// A connector host release that ``LocalConnectorHost/checkRelease(progress:)`` checked, to give to
/// ``LocalConnectorHost/install(_:link:arguments:progress:)``.
///
/// It holds the install script that was checked, so what runs is what was checked, whatever the server serves later.
public struct ConnectorHostRelease: Sendable, Hashable {
    /// The release's version, such as `0.0.43`.
    public let version: String
    let script: Data
    let checksumsSHA256: String?

    /// Whether the release's proof of origin holds for its files.
    ///
    /// False only when ``InstallConfiguration/requireReleaseProof`` was off and the proof could not be fetched.
    public var isProved: Bool { checksumsSHA256 != nil }
}

#if DEBUG
extension ConnectorHostRelease {
    package static func unchecked(version: String, isProved: Bool) -> ConnectorHostRelease {
        let script = "#!/bin/sh\necho 'marfa-connector-host: a stand-in release installs nothing.' >&2\nexit 1\n"
        return ConnectorHostRelease(
            version: version, script: Data(script.utf8),
            checksumsSHA256: isProved ? String(repeating: "0", count: 64) : nil)
    }
}
#endif
#endif
