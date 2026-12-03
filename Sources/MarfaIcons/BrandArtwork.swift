import Foundation
import Synchronization

/// Artwork for `simple-icons:` brand marks, supplied by `MarfaBrandIcons`.
///
/// An app does not make one; it calls `MarfaBrandIcons.register()` once at launch, before any ``TypeIcon`` draws.
public struct BrandArtwork: Sendable {
    let bundle: Bundle
    let ids: Set<String>

    /// Draws the icons named by `ids` from the asset catalog in `bundle`, each an image named like its ID with the
    /// colon a hyphen: `simple-icons-github`.
    public init(bundle: Bundle, ids: some Sequence<String>) {
        self.bundle = bundle
        self.ids = Set(ids)
    }

    private static let registered = Mutex<BrandArtwork?>(nil)

    static var current: BrandArtwork? { registered.withLock { $0 } }

    /// Makes this the source of brand marks for every ``TypeIcon`` and `Image(typeIcon:)`, replacing an earlier one.
    public func register() {
        Self.registered.withLock { $0 = self }
    }

    static func assetName(_ id: String) -> String { id.replacing(":", with: "-") }
}
