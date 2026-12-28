import Foundation

public enum VolumeError: Error, Equatable, Sendable {
    case full
    case disconnected
    /// FAT32 cannot hold files of 4 GB or more.
    case fileTooLarge
    case nameTaken
    case notAFolder
    /// `action` never contains names from the drive, because it can end up in the shared log.
    case io(code: Int32, action: String)
}

public struct DriveEntry: Hashable, Sendable {
    public var name: String
    public var bytes: Int64
    public var isFile: Bool
    public var modified: Double

    public init(name: String, bytes: Int64, isFile: Bool, modified: Double = 0) {
        self.name = name
        self.modified = modified
        self.bytes = bytes
        self.isFile = isFile
    }
}

/// An unfinished copy. It only becomes a real file through `publish`.
public protocol PartialFile: AnyObject, Sendable {
    func write(_ data: Data) throws
    /// Pushes the bytes out of the phone, stamps the date and closes the file.
    func finish(date: Date?) throws
    func discard()
}

/// The backup folder on the drive.
///
/// This is the complete list of things the app can do to a drive. There is deliberately no way to
/// overwrite, rename or delete an existing file: the only files that can be removed are the app's own
/// unfinished copies, and publishing fails if the name is taken.
public protocol BackupVolume: Sendable {
    func freeBytes() throws -> Int64?
    /// Files take up whole blocks of this size, which adds up on drives with large blocks.
    var blockBytes: Int64 { get }
    /// The largest single file the drive's format can hold, if known.
    var largestFile: Int64? { get }
    /// nil when there is nothing at the path.
    func entry(at path: DrivePath) throws -> DriveEntry?
    /// An empty list when the folder does not exist.
    func list(_ folder: String) throws -> [DriveEntry]
    func read(_ path: DrivePath) throws -> Data?
    /// Reads a file piece by piece. Each piece is only valid until `body` returns.
    func read(_ path: DrivePath, _ body: (Data) throws -> Void) throws
    /// Reads the file back from the drive, avoiding the system's cache where possible.
    func digest(of path: DrivePath, progress: (Int64) throws -> Void) throws -> FileDigest
    func digest(ofPartial partial: any PartialFile, progress: (Int64) throws -> Void) throws -> FileDigest
    func makePartial() throws -> any PartialFile
    func publish(_ partial: any PartialFile, as path: DrivePath) throws
    /// Appends to one of the app's own files in its private folder.
    func appendPrivate(_ data: Data, to name: String, flush: Bool) throws
    func removeLeftoverPartials() throws
    /// Pushes a folder's list of names out to the drive, where the drive's format supports it.
    func saveFolder(_ folder: String) throws
}
