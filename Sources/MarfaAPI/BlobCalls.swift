import Foundation
import Marfa

/// A link that serves a file's bytes with no credential until it expires.
///
/// The link keeps working for its whole lifetime even if the credential that asked for it is revoked, so share it
/// only as far as the file may go.
///
/// Printing, dumping or reflecting the value shows no address, which is the credential.
public struct BlobLink: Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let url: URL
    /// The lifetime the server used, which is at most seven days whatever was asked for.
    public let lifetime: Duration
    /// When the link stops working, by this device's clock at the moment the answer was read.
    public let expiresAt: Date

    public var description: String { "BlobLink(expiresAt: \(expiresAt))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror {
        Mirror(self, children: ["lifetime": lifetime, "expiresAt": expiresAt], displayStyle: .struct)
    }
}

/// One store's copy of a file.
public struct BlobCopy: Sendable, Hashable {
    public let storeID: String
    public let kind: BlobStoreKind
    /// Whether the store was detached since, which keeps its record but not its use.
    public let isDetached: Bool
    public let recordedAt: Date
    /// When a check last found the copy intact, or `nil` where none has.
    public let verifiedAt: Date?
}

/// A store the instance holds files in.
public struct BlobStore: Sendable, Hashable {
    public let id: String
    public let kind: BlobStoreKind
    /// Where the store is: a folder's path, or a bucket and prefix.
    public let locator: String
    public let attachedAt: Date
    /// When the store was detached, or `nil` while it is attached.
    public let detachedAt: Date?
    /// What last went wrong with the store, or `nil`.
    public let error: String?
}

/// The stores an instance holds files in, and how many copies it keeps of each file.
public struct BlobStores: Sendable, Hashable {
    public let stores: [BlobStore]
    public let minCopies: Int
}

/// A file nothing refers to, as the last `blob-orphans` run found it.
public struct BlobOrphan: Sendable, Hashable {
    public let hash: String
    public let mimeType: String
    public let size: Int64
    public let reportedAt: Date
}

/// One page of the files nothing refers to, with the totals for the whole list.
public struct BlobOrphanPage: Sendable, Hashable {
    public let orphans: [BlobOrphan]
    /// Pass this as `after` for the next page; `nil` on the last.
    public let next: String?
    /// How many files the whole list holds, not only this page.
    public let count: Int
    /// The total size of the whole list in bytes.
    public let size: Int64
    /// When the last `blob-orphans` run finished, or `nil` when that run did not succeed.
    public let foundAt: Date?
}

extension Server {
    private static func blobHash(_ hash: String) throws(MarfaError) -> String {
        guard hash.wholeMatch(of: /sha256:[0-9a-f]{64}/) != nil else {
            throw .invalid(message: "a file's hash is sha256: and 64 lowercase hexadecimal digits")
        }
        return Server.segment(hash)
    }

    /// A link that serves the file `hash` without a credential, for `lifetime` (an hour where none is given, and at
    /// most seven days).
    ///
    /// Throws ``OwnerRefusal/blobNotFound`` where no file has the hash or nothing the credential can read refers to it.
    public func blobLink(
        _ hash: String, lifetime: Duration? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> BlobLink {
        let path = "/blobs/\(try Server.blobHash(hash))/url"
        var query: [URLQueryItem] = []
        if let lifetime {
            let seconds = lifetime.components.seconds
            guard seconds >= 1 else { throw .invalid(message: "a link lasts at least one second") }
            query.append(URLQueryItem(name: "ttl_seconds", value: String(seconds)))
        }
        let data = try await send("GET", path, query: query, timeout: timeout)
        let received = Date()
        return try connectorParse("a file link", data) { object in
            guard let url = URL(string: try object.text("url")), url.scheme != nil else { throw ConnectorReadFault() }
            let seconds = try object.bytes("ttl_seconds")
            return BlobLink(
                url: url, lifetime: .seconds(seconds), expiresAt: received.addingTimeInterval(TimeInterval(seconds)))
        }
    }

    /// The stores that hold a copy of the file `hash`, in one answer.
    public func blobCopies(_ hash: String, timeout: Duration = Server.defaultTimeout) async throws(MarfaError)
        -> [BlobCopy]
    {
        let data = try await send("GET", "/blobs/\(try Server.blobHash(hash))/copies", timeout: timeout)
        let listing = try connectorParse("the copies of a file", data) { object in
            (
                try object.entries("data").map {
                    BlobCopy(
                        storeID: try $0.text("store_id"), kind: .init(rawValue: try $0.text("kind")),
                        isDetached: try $0.flag("detached"), recordedAt: try $0.date("recorded_at"),
                        verifiedAt: try $0.optionalDate("verified_at"))
                }, object
            )
        }
        try wholeAnswer("the copies of a file", listing.1)
        return listing.0
    }

    /// Deletes one store's copy of the file `hash`.
    ///
    /// Needs `blobs.manage`.
    ///
    /// Throws ``OwnerRefusal/blobNotFound``, ``OwnerRefusal/blobCopyNotFound``, ``OwnerRefusal/copiesBelowMinimum``
    /// where fewer live copies than ``BlobStores/minCopies`` would stay, ``OwnerRefusal/copyHeldByBackup`` and
    /// ``OwnerRefusal/storeUnavailable``.
    public func deleteBlobCopy(
        _ hash: String, in storeID: String, expecting instanceID: String? = nil,
        timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) {
        let path = "/blobs/\(try Server.blobHash(hash))/copies/\(Server.segment(storeID))"
        let data = try await ownerWrite("DELETE", path, instanceID: instanceID, timeout: timeout)
        try connectorParse("the deletion of a copy", data) { object in
            guard object["ok"]?.bool == true else { throw ConnectorReadFault() }
        }
    }

    /// Every store the instance has attached, including ones it detached, and the fewest copies it keeps of a file.
    ///
    /// Needs `instance.read`.
    public func blobStores(timeout: Duration = Server.defaultTimeout) async throws(MarfaError) -> BlobStores {
        let data = try await send("GET", "/blobs/stores", timeout: timeout)
        let listing = try connectorParse("the file stores", data) { object in
            (
                BlobStores(
                    stores: try object.entries("data").map {
                        BlobStore(
                            id: try $0.text("id"), kind: .init(rawValue: try $0.text("kind")),
                            locator: try $0.text("locator"), attachedAt: try $0.date("attached_at"),
                            detachedAt: try $0.optionalDate("detached_at"), error: try $0.optionalText("error"))
                    }, minCopies: try object.optionalCount("min_copies") ?? 0), object
            )
        }
        try wholeAnswer("the file stores", listing.1)
        return listing.0
    }

    /// One page of the files nothing refers to, oldest first, as the last `blob-orphans` run found them.
    ///
    /// `limit` is 1 to 200, and the server's default applies when it is `nil`. Throws ``MarfaError/invalid(message:)``
    /// before a request is sent for a `limit` outside that. Needs `instance.read`.
    public func blobOrphans(
        after cursor: String? = nil, limit: Int? = nil, timeout: Duration = Server.defaultTimeout
    ) async throws(MarfaError) -> BlobOrphanPage {
        let query = try ownerPage(after: cursor, limit: limit, maximum: 200, "the unreferenced files")
        let data = try await send("GET", "/blobs/orphans", query: query, timeout: timeout)
        return try connectorParse("the unreferenced files", data) { object in
            BlobOrphanPage(
                orphans: try object.entries("data").map {
                    BlobOrphan(
                        hash: try $0.text("hash"), mimeType: try $0.text("mime_type"), size: try $0.bytes("size_bytes"),
                        reportedAt: try $0.date("reported_at"))
                },
                next: try object.next(), count: try object.count("count"),
                size: try object.bytes("size_bytes"), foundAt: try object.optionalDate("found_at"))
        }
    }
}
