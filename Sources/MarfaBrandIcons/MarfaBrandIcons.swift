import Foundation
import MarfaIcons

/// The brand marks of the Simple Icons release Marfa pins.
///
/// Call ``register()`` once at launch, before any `TypeIcon` draws. Without the call, or without this product, a
/// `simple-icons:` ID draws the fallback.
public enum MarfaBrandIcons {
    /// Makes this artwork the source of brand marks for `TypeIcon` and `Image(typeIcon:)`.
    public static func register() {
        artwork.register()
    }

    /// The release of `@iconify-json/simple-icons` the artwork comes from.
    public static var version: String { SimpleIconsIconSet.version }

    /// Every icon ID the server accepts from that release.
    public static var ids: [String] { SimpleIconsIconSet.ids }

    static let bundle = Bundle.module

    static let artwork = BrandArtwork(bundle: bundle, ids: SimpleIconsIconSet.ids)
}
