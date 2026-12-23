#if os(macOS)
import Foundation
import Marfa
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
        return try Marfa.provenFiles(
            source, version: release, proof: bundle, file: file.name, sha256: file.sha256
        ).map { FileDigest(name: $0.name, sha256: $0.sha256) }
    }
}
#endif
