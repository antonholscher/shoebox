import BackupCore
import Foundation

/// A drive the app can use right now.
struct ConnectedDrive: Sendable {
    let backup: BackupDrive
    let folder: URL
    let name: String
    /// Ends the app's permission when the last user lets go.
    let access: FolderAccess
}

final class FolderAccess: Sendable {
    private let url: URL
    private let started: Bool

    init(_ url: URL) {
        self.url = url
        started = url.startAccessingSecurityScopedResource()
    }

    deinit { if started { url.stopAccessingSecurityScopedResource() } }
}

enum DriveAccessError: LocalizedError {
    case onThisPhone, onNetwork, noAccess, readOnly, full, insideBackup, listUnreadable, disconnected

    var errorDescription: String? {
        switch self {
        case .onThisPhone: "That folder is on the iPhone itself. Choose a folder on your external drive."
        case .onNetwork: "That folder is on a network server. Choose a folder on a drive plugged into this iPhone."
        case .readOnly: "This drive can only be read. Drives formatted as NTFS cannot be written by iPhone; use exFAT. Some drives also have a write-protection switch."
        case .full: "The drive is completely full."
        case .insideBackup: "This folder is inside your backup. Choose the Photo Backup folder itself, or the drive."
        case .listUnreadable: "The app's list on this drive could not be read. The drive may be damaged. Check it on a computer, or use another drive."
        case .disconnected: "The drive was disconnected. Plug it in again and retry."
        case .noAccess: "iOS did not give access to that folder. Unplug the drive, plug it back in and try again."
        }
    }
}

/// Remembers the folder the user picked. iOS may forget it when a drive is unplugged, in which case
/// the user picks it again. The backup itself is recognised by its own identity file, never by name.
enum DriveAccess {
    private static let bookmarkKey = "driveBookmark"

    static var hasPickedBefore: Bool { UserDefaults.standard.data(forKey: bookmarkKey) != nil }

    static func open(picked: URL) async throws -> ConnectedDrive {
        let access = FolderAccess(picked)
        if !TestSupport.isActive, isOnThisPhone(picked) { throw DriveAccessError.onThisPhone }
        if isOnNetwork(picked) { throw DriveAccessError.onNetwork }
        let drive = try connect(picked, access: access)
        do {
            UserDefaults.standard.set(try picked.bookmarkData(), forKey: bookmarkKey)
        } catch {
            Diagnostics.log("bookmark not saved: \(Diagnostics.code(error))")
        }
        return drive
    }

    /// nil when no remembered drive is plugged in, or iOS no longer grants access to it.
    static func reopen() async -> ConnectedDrive? {
        guard let bookmark = UserDefaults.standard.data(forKey: bookmarkKey) else { return nil }
        var isStale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &isStale) else { return nil }
        let access = FolderAccess(url)
        // Never create anything here: only an existing backup counts as the remembered drive.
        guard let folder = existingBackup(in: url), let drive = try? connect(folder, access: access) else { return nil }
        Diagnostics.log("drive reopened from bookmark, stale=\(isStale)")
        if isStale, let fresh = try? url.bookmarkData() { UserDefaults.standard.set(fresh, forKey: bookmarkKey) }
        return drive
    }

    private static func existingBackup(in url: URL) -> URL? {
        guard (try? url.checkResourceIsReachable()) == true else { return nil }
        return BackupFolder.existing(in: url)
    }

    private static func connect(_ url: URL, access: FolderAccess) throws -> ConnectedDrive {
        let folder: URL
        if (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true { throw DriveAccessError.readOnly }
        do { folder = try BackupFolder.locate(in: url) } catch BackupFolder.LocateError.insideBackup {
            throw DriveAccessError.insideBackup
        } catch let error as CocoaError {
            Diagnostics.log("folder not usable: \(Diagnostics.code(error))")
            switch error.code {
            case .fileWriteVolumeReadOnly: throw DriveAccessError.readOnly
            case .fileWriteOutOfSpace: throw DriveAccessError.full
            default: throw DriveAccessError.noAccess
            }
        }
        let volumeName = (try? url.resourceValues(forKeys: [.volumeLocalizedNameKey]))?.volumeLocalizedName
        let backup: BackupDrive
        do { backup = try BackupDrive(volume: DiskVolume(root: folder)) } catch let error as VolumeError {
            Diagnostics.log("backup not opened: \(Diagnostics.code(error))")
            switch error {
            case .full: throw DriveAccessError.full
            case .disconnected: throw DriveAccessError.disconnected
            case .io(EROFS, _), .io(EACCES, _), .io(EPERM, _): throw DriveAccessError.readOnly
            default: throw DriveAccessError.listUnreadable
            }
        }
        return ConnectedDrive(backup: backup, folder: folder,
                              name: volumeName ?? url.lastPathComponent, access: access)
    }

    /// Only refuses what is certainly a server. The type is logged to learn how real drives look.
    private static func isOnNetwork(_ url: URL) -> Bool {
        var info = statfs()
        guard statfs(url.path, &info) == 0 else { return false }
        let type = withUnsafeBytes(of: info.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        Diagnostics.log("file system \(type), local=\(info.f_flags & UInt32(MNT_LOCAL) != 0), block=\(info.f_bsize)")
        return ["smbfs", "nfs", "webdav", "afpfs"].contains(type.lowercased())
    }

    private static func isOnThisPhone(_ url: URL) -> Bool {
        var picked = stat(), home = stat()
        guard stat(url.path, &picked) == 0, stat(NSHomeDirectory(), &home) == 0 else { return false }
        return picked.st_dev == home.st_dev
    }
}
