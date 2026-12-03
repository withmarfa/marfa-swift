import Marfa
import SwiftUI

extension Image {
    /// The image for a type's icon, given as an Iconify ID such as `lucide:book-open`.
    ///
    /// It tints with `foregroundStyle`. Artwork has no font to scale with, so it has its natural size of 24 points;
    /// ``TypeIcon`` sizes it to sit beside text.
    public init(typeIcon id: String?) {
        let brand = BrandArtwork.current
        self.init(artwork: TypeIconArtwork(id: id, brand: brand), brand: brand)
    }

    init(artwork: TypeIconArtwork, brand: BrandArtwork?) {
        switch artwork {
        case .symbol(let symbol): self.init(systemName: symbol)
        case .lucide(let id): self = Image(TypeIconArtwork.assetName(id), bundle: .module).renderingMode(.template)
        case .brand(let id):
            guard let brand else {
                self.init(systemName: TypeIconArtwork.fallbackSymbol)
                return
            }
            self = Image(BrandArtwork.assetName(id), bundle: brand.bundle).renderingMode(.template)
        case .fallback: self.init(systemName: TypeIconArtwork.fallbackSymbol)
        }
    }
}

/// A type's icon, which tints with `foregroundStyle` and sizes with the surrounding font.
///
/// A `nil` ID, a bare name, an unknown set or name, and a `simple-icons:` ID with no brand artwork registered draw a
/// fallback and never fail.
public struct TypeIcon: View {
    private let id: String?
    @ScaledMetric(relativeTo: .body) private var drawnSize: CGFloat = 17

    /// `id` is an Iconify ID such as `lucide:book-open`, as `ItemType.icon` holds it.
    public init(id: String?) {
        self.id = id
    }

    public init(_ type: ItemType) {
        self.init(id: type.icon)
    }

    public var body: some View {
        let brand = BrandArtwork.current
        let artwork = TypeIconArtwork(id: id, brand: brand)
        let image = Image(artwork: artwork, brand: brand)
        switch artwork {
        case .lucide, .brand:
            image.resizable().aspectRatio(contentMode: .fit).frame(width: drawnSize, height: drawnSize)
        case .symbol, .fallback:
            image
        }
    }
}
