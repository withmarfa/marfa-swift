#if DEBUG
import MarfaAPI
#if os(macOS)
import MarfaInstall
#endif

extension PluginRelease {
    /// A release at `address` that takes any proof of origin, for a test that serves plugins of its own.
    ///
    /// Everything else holds: `address` ends in `v` and a version, or its `plugins.json` redirects to one that does;
    /// `attestation.sigstore.json` is served beside `plugins.json`, with any content; and each bundle has the SHA-256
    /// the index lists.
    public static func acceptingAnyProof(at address: String, timeout: Duration = .seconds(30))
        throws(PluginReleaseError) -> PluginRelease
    {
        try unproved(address: address, timeout: timeout)
    }
}

#if os(macOS)
extension ConnectorHostRelease {
    /// A release made from nothing, for a test that stands in for ``LocalConnectorHost``.
    ///
    /// Its install script only refuses, so installing it changes nothing.
    public static func standIn(version: String = "0.0.43", isProved: Bool = true) -> ConnectorHostRelease {
        unchecked(version: version, isProved: isProved)
    }
}
#endif
#endif
