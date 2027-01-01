import Foundation

/// The Sigstore bundle `proof` with its transparency log's key changed to one no trust root holds.
public func namingAnUnknownLog(_ proof: Data) throws -> Data {
    let named = try /"logId":\s*\{\s*"keyId":\s*"([^"]+)"/.firstMatch(in: String(decoding: proof, as: UTF8.self))
    guard let key = named?.output.1 else { throw CocoaError(.coderReadCorrupt) }
    let unknown = Data(repeating: 7, count: 32).base64EncodedString()
    return Data(String(decoding: proof, as: UTF8.self).replacingOccurrences(of: key, with: unknown).utf8)
}
