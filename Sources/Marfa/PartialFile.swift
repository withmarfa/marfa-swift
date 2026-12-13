import Foundation

package final class PartialFile: @unchecked Sendable {
    private let handle: FileHandle
    private let folder: URL
    private let path: URL
    package let destination: URL

    private init(handle: FileHandle, folder: URL, path: URL, destination: URL) {
        self.handle = handle
        self.folder = folder
        self.path = path
        self.destination = destination
    }

    // The file is written in a temporary folder on the destination's volume, so nothing else is created beside the
    // destination, which a sandboxed app granted that one file could not do.
    static func beside(_ destination: URL) throws(MarfaError) -> PartialFile {
        let target = try checkedDestination(destination)
        let name = target.lastPathComponent
        let folder: URL
        do {
            folder = try FileManager.default.url(
                for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: target, create: true)
        } catch {
            throw .io(message: "\(name) could not be written: \(error.localizedDescription)")
        }
        let path = folder.appendingPathComponent(UUID().uuidString)
        let descriptor = open(path.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else {
            let reason = String(cString: strerror(errno))
            try? FileManager.default.removeItem(at: folder)
            throw .io(message: "\(name) could not be written: \(reason)")
        }
        return PartialFile(
            handle: FileHandle(fileDescriptor: descriptor, closeOnDealloc: true), folder: folder, path: path,
            destination: target)
    }

    // What has been written so far, for a check before the file is placed.
    package var url: URL { path }

    func write(_ data: Data) throws {
        do {
            try handle.write(contentsOf: data)
        } catch {
            throw MarfaError.io(message: "the export could not be written: \(error.localizedDescription)")
        }
    }

    package func publish() throws(MarfaError) {
        do {
            try handle.synchronize()
            try handle.close()
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: path)
        } catch {
            throw .io(message: "the export could not be moved into place: \(error.localizedDescription)")
        }
        try? FileManager.default.removeItem(at: folder)
    }

    // Keeps the file as `<destination>.incomplete`, replacing only an earlier file of that name, and answers where it
    // is. Where that name cannot be taken (a folder is there, or the app may write only the destination), the file stays
    // in its temporary folder and that is where it is answered, so the caller gets the bytes back. `destination` is not touched.
    package func keepApart() -> URL {
        try? handle.synchronize()
        try? handle.close()
        let incomplete = destination.deletingLastPathComponent()
            .appendingPathComponent(destination.lastPathComponent + ".incomplete")
        var isFolder: ObjCBool = false
        let held = FileManager.default.fileExists(atPath: incomplete.path, isDirectory: &isFolder)
        guard !(held && isFolder.boolValue),
            (try? FileManager.default.replaceItemAt(incomplete, withItemAt: path)) != nil
        else { return path }
        try? FileManager.default.removeItem(at: folder)
        return incomplete
    }

    func discard() {
        try? handle.close()
        try? FileManager.default.removeItem(at: folder)
    }
}

// A destination is a file URL that is no folder and whose folder exists, checked before an export starts.
package func checkedDestination(_ destination: URL) throws(MarfaError) -> URL {
    guard destination.isFileURL, !destination.lastPathComponent.isEmpty else {
        throw .invalid(message: "the destination of an export is a file URL")
    }
    let target = destination.standardizedFileURL
    let name = target.lastPathComponent
    var isFolder: ObjCBool = false
    if FileManager.default.fileExists(atPath: target.path, isDirectory: &isFolder), isFolder.boolValue {
        throw .io(message: "\(name) is a folder, so the export was not written. Choose a file name.")
    }
    var holdsFolder: ObjCBool = false
    let parent = target.deletingLastPathComponent().path
    guard FileManager.default.fileExists(atPath: parent, isDirectory: &holdsFolder), holdsFolder.boolValue else {
        throw .io(message: "the folder for \(name) does not exist, so the export was not written")
    }
    return target
}
