import Foundation
import Testing

@testable import Marfa

private let instance = "0195f3a2-7c4e-7b21-9a3d-5e6f7a8b9c0d"
private let item = "0195f3a2-8d11-7e42-8b5c-1a2b3c4d5e6f"

@Suite struct ItemAppLinkTests {
    private let valid = "marfa://\(instance)/\(item)"

    @Test func readsTheLinkMarfaWrites() throws {
        let link = try #require(ItemAppLink(parsing: valid))
        #expect(link.instanceID == instance)
        #expect(link.itemID == item)
    }

    @Test func theSchemeIgnoresCaseAndAnInstanceIDNeedNotBeV7() throws {
        #expect(ItemAppLink(parsing: "MARFA://\(instance)/\(item)")?.url.absoluteString == valid)
        #expect(ItemAppLink(parsing: "marfa://3f2504e0-4f89-41d3-9a0c-0305e82c3301/\(item)") != nil)
    }

    @Test(arguments: [
        ("empty", ""),
        ("scheme only", "marfa://"),
        ("other scheme", "marfb://\(instance)/\(item)"),
        ("https", "https://\(instance)/\(item)"),
        ("no slashes", "marfa:\(instance)/\(item)"),
        ("uppercase instance", "marfa://\(instance.uppercased())/\(item)"),
        ("uppercase item", "marfa://\(instance)/\(item.uppercased())"),
        ("one uppercase digit", "marfa://\(instance)/\(item.dropLast())F"),
        ("trailing slash", "marfa://\(instance)/\(item)/"),
        ("extra segment", "marfa://\(instance)/\(item)/\(item)"),
        ("missing item", "marfa://\(instance)/"),
        ("missing instance", "marfa:///\(item)"),
        ("query", "marfa://\(instance)/\(item)?open=1"),
        ("empty query", "marfa://\(instance)/\(item)?"),
        ("fragment", "marfa://\(instance)/\(item)#top"),
        ("port", "marfa://\(instance):80/\(item)"),
        ("user", "marfa://me@\(instance)/\(item)"),
        ("percent-encoded hyphens", "marfa://\(instance)/\(item.replacingOccurrences(of: "-", with: "%2D"))"),
        ("percent-encoded slash", "marfa://\(instance)%2F\(item)"),
        ("leading space", " marfa://\(instance)/\(item)"),
        ("trailing space", "marfa://\(instance)/\(item) "),
        ("newline", "marfa://\(instance)/\(item)\n"),
        ("null byte", "marfa://\(instance)/\(item)\u{0}"),
        ("right-to-left mark", "marfa://\(instance)/\u{200F}\(item)"),
        ("zero-width space", "marfa://\(instance)/\(item.prefix(8))\u{200B}\(item.dropFirst(8))"),
        ("full-width digit", "marfa://\(instance)/\(item.dropLast())\u{FF10}"),
        ("version 4 item", "marfa://\(instance)/3f2504e0-4f89-41d3-9a0c-0305e82c3301"),
        ("wrong variant", "marfa://\(instance)/0195f3a2-8d11-7e42-cb5c-1a2b3c4d5e6f"),
        ("braced item", "marfa://\(instance)/{\(item)}"),
        ("no hyphens", "marfa://\(instance)/\(item.replacingOccurrences(of: "-", with: ""))"),
        ("dot segment", "marfa://\(instance)/../\(item)"),
        ("over long", "marfa://\(instance)/\(item)" + String(repeating: "0", count: 4096)),
    ])
    func refuses(_ form: String, _ text: String) {
        #expect(ItemAppLink(parsing: text) == nil, "\(form)")
        #expect(URL(string: text).flatMap(ItemAppLink.init) == nil, "\(form)")
    }

    @Test func buildsOnlyFromIDsInTheirForm() {
        #expect(ItemAppLink(instanceID: instance.uppercased(), itemID: item) == nil)
        #expect(ItemAppLink(instanceID: instance, itemID: "note-1") == nil)
        #expect(ItemAppLink(instanceID: "", itemID: item) == nil)
    }

    @Test func aBuiltLinkReadsBackAsItself() throws {
        for _ in 0..<50 {
            let id = ItemID.make()
            let place = UUID().uuidString.lowercased()
            let built = try #require(ItemAppLink(instanceID: place, itemID: id))
            #expect(built.url.absoluteString == "marfa://\(place)/\(id)")
            #expect(ItemAppLink(built.url) == built)
            #expect(ItemAppLink(parsing: built.url.absoluteString) == built)
        }
    }
}

@Suite struct ItemWebLinkTests {
    @Test(arguments: [
        ("https://marfa.example", "https://marfa.example"),
        ("https://marfa.example:8443", "https://marfa.example:8443"),
        ("http://localhost:3000", "http://localhost:3000"),
        ("http://127.0.0.1:3000", "http://127.0.0.1:3000"),
        ("http://[::1]:3000", "http://[::1]:3000"),
        ("HTTPS://Marfa.Example", "https://marfa.example"),
        ("https://marfa.example:443", "https://marfa.example"),
    ])
    func readsTheLinkMarfaWrites(written: String, origin: String) throws {
        let link = try #require(ItemWebLink(parsing: "\(written)/i/\(item)"))
        #expect(link.origin == origin)
        #expect(link.itemID == item)
        #expect(link.url.absoluteString == "\(origin)/i/\(item)")
    }

    @Test func aTextWithNonASCIIBytesIsRefusedButAURLWithAUnicodeHostIsItsPunycode() throws {
        #expect(ItemWebLink(parsing: "https://marfa.exämple/i/\(item)") == nil)
        let unicode = try #require(URL(string: "https://marfa.exämple/i/\(item)"))
        #expect(ItemWebLink(unicode)?.origin == "https://marfa.xn--exmple-cua")
    }

    @Test(arguments: [
        ("empty", ""),
        ("no origin", "/i/\(item)"),
        ("other scheme", "ftp://marfa.example/i/\(item)"),
        ("app scheme", "marfa://marfa.example/i/\(item)"),
        ("no scheme", "marfa.example/i/\(item)"),
        ("another path", "https://marfa.example/j/\(item)"),
        ("a path before", "https://marfa.example/notes/i/\(item)"),
        ("trailing slash", "https://marfa.example/i/\(item)/"),
        ("query", "https://marfa.example/i/\(item)?a=1"),
        ("fragment", "https://marfa.example/i/\(item)#top"),
        ("query on the origin", "https://marfa.example?x=1/i/\(item)"),
        ("user", "https://me@marfa.example/i/\(item)"),
        ("user and password", "https://me:pw@marfa.example/i/\(item)"),
        ("empty host", "https:///i/\(item)"),
        ("port zero", "https://marfa.example:0/i/\(item)"),
        ("port too large", "https://marfa.example:65536/i/\(item)"),
        ("port with letters", "https://marfa.example:80a/i/\(item)"),
        ("empty port", "https://marfa.example:/i/\(item)"),
        ("backslash", "https://marfa.example\\@evil.example/i/\(item)"),
        ("percent in host", "https://marfa%2eexample/i/\(item)"),
        ("space in host", "https://marfa .example/i/\(item)"),
        ("uppercase item", "https://marfa.example/i/\(item.uppercased())"),
        ("version 4 item", "https://marfa.example/i/3f2504e0-4f89-41d3-9a0c-0305e82c3301"),
        ("percent-encoded item", "https://marfa.example/i/\(item.replacingOccurrences(of: "-", with: "%2D"))"),
        ("no hyphens", "https://marfa.example/i/\(item.replacingOccurrences(of: "-", with: ""))"),
        ("leading space", " https://marfa.example/i/\(item)"),
        ("trailing newline", "https://marfa.example/i/\(item)\n"),
        ("zero-width space", "https://marfa.example/i/\(item.prefix(8))\u{200B}\(item.dropFirst(8))"),
    ])
    func refuses(_ form: String, _ text: String) {
        #expect(ItemWebLink(parsing: text) == nil, "\(form)")
        #expect(URL(string: text).flatMap(ItemWebLink.init) == nil, "\(form)")
    }

    @Test func buildsOnlyFromAnOriginAndAnItemID() {
        #expect(ItemWebLink(origin: "https://marfa.example/", itemID: item) == nil)
        #expect(ItemWebLink(origin: "https://marfa.example/notes", itemID: item) == nil)
        #expect(ItemWebLink(origin: "marfa.example", itemID: item) == nil)
        #expect(ItemWebLink(origin: "https://marfa.example", itemID: "note-1") == nil)
    }

    @Test func aBuiltLinkReadsBackAsItself() throws {
        for origin in ["https://marfa.example", "http://localhost:3000", "https://[::1]:8443"] {
            let id = ItemID.make()
            let built = try #require(ItemWebLink(origin: origin, itemID: id))
            #expect(ItemWebLink(built.url) == built)
            #expect(ItemWebLink(parsing: built.url.absoluteString) == built)
        }
    }
}
