import Darwin
import Foundation
import os

/// Private workspace for one Drive restore, hidden directly inside the recordings root so the
/// final move stays on one volume and nothing is written outside the folder the user chose.
///
/// Downloads go into the nested `payload` folder, never beside the owner file. Code that inspects
/// the root's immediate children therefore never sees staged audio or a manifest, including the
/// audio cleanup, which does not skip hidden folders.
///
/// The owner file is locked with `flock` for as long as the restore runs. The kernel drops the
/// lock when the process exits, however it exits, so an unlocked owner file means the restore ended.
public final class DriveRestoreStaging {
    static let prefix = ".drive-restore-"
    static let ownerFileName = "owner.lock"
    static let payloadName = "payload"

    let folder: URL
    let payload: URL
    private let ownerDescriptor: Int32

    init(in root: URL) throws {
        let fm = FileManager.default
        let folder = root.appendingPathComponent(Self.prefix + UUID().uuidString, isDirectory: true)
        let payload = folder.appendingPathComponent(Self.payloadName, isDirectory: true)
        let attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: attributes)
        do {
            try fm.createDirectory(at: payload, withIntermediateDirectories: false, attributes: attributes)
            ownerDescriptor = try Self.claim(folder)
        } catch {
            try? fm.removeItem(at: folder)
            throw error
        }
        self.folder = folder
        self.payload = payload
    }

    deinit { close(ownerDescriptor) }

    /// Removes the workspace while its lock is still held.
    func discard() {
        try? Self.remove(folder)
    }

    /// Deletes workspaces left in `root` by restores that were killed. Anything that is not
    /// provably a finished restore from this Mac stays where it is, and failures are only logged.
    public static func removeStale(in root: URL) {
        guard let host = hostID(),
            let names = try? FileManager.default.contentsOfDirectory(atPath: root.path)
        else { return }
        for name in names {
            guard name.hasPrefix(prefix), let id = UUID(uuidString: String(name.dropFirst(prefix.count))),
                name == prefix + id.uuidString
            else { continue }
            let folder = root.appendingPathComponent(name, isDirectory: true)
            let directory = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard directory >= 0 else { continue }
            defer { close(directory) }
            let owner = openat(directory, ownerFileName, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard owner >= 0 else { continue }
            defer { close(owner) }
            var info = stat()
            guard fstat(owner, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                flock(owner, LOCK_EX | LOCK_NB) == 0
            else { continue }
            do {
                // Locks do not reach other Macs, so a synced or shared folder can hold a restore
                // that is still running elsewhere. Only its own Mac may remove it.
                let handle = FileHandle(fileDescriptor: owner, closeOnDealloc: false)
                guard try handle.readToEnd() == Data(host.utf8),
                    try FileManager.default.contentsOfDirectory(atPath: folder.path)
                        .allSatisfy([ownerFileName, payloadName, ".DS_Store"].contains)
                else { continue }
                try remove(folder)
            } catch {
                Logger(subsystem: "com.sotto.core", category: "DriveRestore").warning(
                    "Could not remove a stale restore folder: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    /// The owner file goes last. If deletion is interrupted, the next launch can still finish it.
    private static func remove(_ folder: URL) throws {
        let fm = FileManager.default
        let payload = folder.appendingPathComponent(payloadName, isDirectory: true)
        do { try fm.removeItem(at: payload) } catch CocoaError.fileNoSuchFile {}
        try fm.removeItem(at: folder)
    }

    /// Locks the owner file before giving it its final name, so cleanup can never find it unlocked
    /// while the restore is starting.
    private static func claim(_ folder: URL) throws -> Int32 {
        let owner = folder.appendingPathComponent(ownerFileName)
        let pending = folder.appendingPathComponent(ownerFileName + ".pending")
        let descriptor = open(pending.path, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw currentError() }
        do {
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw currentError() }
            try FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
                .write(contentsOf: Data((hostID() ?? "").utf8))
            guard rename(pending.path, owner.path) == 0 else { throw currentError() }
        } catch {
            close(descriptor)
            throw error
        }
        return descriptor
    }

    private static func currentError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func hostID() -> String? {
        var id = UUID().uuid
        var wait = timespec(tv_sec: 1, tv_nsec: 0)
        let status = withUnsafeMutableBytes(of: &id) {
            gethostuuid($0.bindMemory(to: UInt8.self).baseAddress!, &wait)
        }
        return status == 0 ? UUID(uuid: id).uuidString : nil
    }
}
