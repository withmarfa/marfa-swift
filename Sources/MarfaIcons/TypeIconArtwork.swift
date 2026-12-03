import Foundation

/// What draws a type's icon.
public enum TypeIconArtwork: Sendable, Hashable {
    case symbol(String)
    /// The Lucide artwork of this ID, for one with no suitable SF Symbol.
    case lucide(String)
    /// The Simple Icons mark of this ID, from a registered ``BrandArtwork``.
    case brand(String)
    /// A symbol for a type with no icon, and for an ID this package cannot draw, which a server newer than the SDK can
    /// send.
    case fallback

    public static let fallbackSymbol = "square.dashed"

    /// The artwork for an Iconify ID such as `lucide:book-open`; `nil` means no type in a chain sets an icon.
    public init(id: String?) {
        self.init(id: id, brand: BrandArtwork.current)
    }

    init(id: String?, brand: BrandArtwork?) {
        guard let id else {
            self = .fallback
            return
        }
        if let symbol = LucideSymbols.table[id] {
            self = .symbol(symbol)
        } else if Self.drawn.contains(id) {
            self = .lucide(id)
        } else if brand?.ids.contains(id) == true {
            self = .brand(id)
        } else {
            self = .fallback
        }
    }

    static let drawn: Set<String> = Set(LucideIconSet.ids).subtracting(LucideSymbols.table.keys)

    static let bundle = Bundle.module

    static func assetName(_ id: String) -> String { BrandArtwork.assetName(id) }
}
