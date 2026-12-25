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
    case onThisPhone, noAccess

    var errorDescription: String? {
        switch self {
        case .onThisPhone: "That folder is on the iPhone itself. Choose a folder on your external drive."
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
        do { folder = try BackupFolder.locate(in: url) } catch let error as NSError where error.domain == NSCocoaErrorDomain {
            Diagnostics.log("folder not usable: \(Diagnostics.code(error))")
            throw DriveAccessError.noAccess
        }
        let volumeName = (try? url.resourceValues(forKeys: [.volumeLocalizedNameKey]))?.volumeLocalizedName
        return ConnectedDrive(backup: try BackupDrive(volume: DiskVolume(root: folder)), folder: folder,
                              name: volumeName ?? url.lastPathComponent, access: access)
    }

    private static func isOnThisPhone(_ url: URL) -> Bool {
        var picked = stat(), home = stat()
        guard stat(url.path, &picked) == 0, stat(NSHomeDirectory(), &home) == 0 else { return false }
        return picked.st_dev == home.st_dev
    }
}
