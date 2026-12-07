import Foundation

extension WorkingCopy {
    /// The bytes the store at `store` takes on disk: the database and the logs SQLite keeps beside it.
    ///
    /// It counts the file at `store` and its `-wal`, `-shm` and `-journal` files, each by its length, and counts a file
    /// that is absent as zero, so a store never made reports zero. It leaves out the files the store fetched and the
    /// writer lock, so show it beside ``Status/items`` as the store's own size, not as everything the copy keeps.
    /// It reads the files without opening the store, so it works while the store is open anywhere.
    ///
    /// Throws `MarfaError.store` for a file that exists and cannot be read.
    public static func sizeOnDisk(of store: URL) async throws -> Int64 {
        let path = store.path
        return try await background {
            try ["", "-wal", "-shm", "-journal"].reduce(into: Int64(0)) { total, suffix in
                total += try fileLength(atPath: path + suffix)
            }
        }
    }
}

private func fileLength(atPath path: String) throws -> Int64 {
    do {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        guard attributes[.type] as? FileAttributeType == .typeRegular else { return 0 }
        return (attributes[.size] as? NSNumber)?.int64Value ?? 0
    } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
        return 0
    } catch {
        throw MarfaError.store(message: "The size of \(path) cannot be read: \(error.localizedDescription)")
    }
}
