#if os(macOS)
import Foundation
import MarfaCore

struct CoreReleaseProof: ProofChecker {
    func provenFiles(_ repository: ReleaseRepository, release: String, bundle: Data, covering file: FileDigest)
        throws(ProofRefusal) -> [FileDigest]
    {
        let source: ReleaseSource =
            switch repository {
            case .marfa: .marfa
            case .plugins: .plugins
            }
        do {
            return try releaseProof(
                source: source, version: release, bundle: bundle, file: file.name, sha256: file.sha256
            ).map { FileDigest(name: $0.name, sha256: $0.sha256) }
        } catch ProofError.Refused(let reason) {
            throw ProofRefusal(reason: reason)
        } catch ProofError.Fault(let message) {
            throw ProofRefusal(reason: "The release's proof could not be checked: \(message)")
        } catch {
            throw ProofRefusal(reason: "The release's proof could not be checked: \(error)")
        }
    }
}
#endif
