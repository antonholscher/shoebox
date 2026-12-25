import Foundation

/// Which photos a run covers.
public enum BackupScope: Hashable, Sendable {
    case everything
    /// Year 0 stands for photos without a date.
    case years(Set<Int>)
    /// From the oldest photo on, passing over items that no longer fit in this many bytes.
    case oldestFitting(bytes: Int64)
}

public struct PlannedAsset: Hashable, Sendable {
    public var summary: AssetSummary
    public var month: CaptureMonth
    public var bytes: Int64
}

public struct YearSummary: Hashable, Sendable, Identifiable {
    /// 0 stands for photos without a date.
    public var year: Int
    public var total: Int
    public var new: Int
    public var newBytes: Int64
    public var id: Int { year }
}

public enum FitVerdict: Hashable, Sendable {
    case fits
    /// The sizes are estimates and it is close, so it may not fit.
    case tight
    case tooLarge(missing: Int64)
    /// The drive did not say how much space it has.
    case unknown
}

/// What a backup would involve, worked out before anything is written.
public struct BackupPlan: Sendable {
    public let new: [PlannedAsset]
    public let alreadyBackedUp: [AssetSummary]
    /// Copied as far as possible, but Photos is missing part of the item.
    public let incomplete: [AssetSummary]
    public let years: [YearSummary]
    public let freeBytes: Int64?
    /// True when some sizes had to be guessed.
    public let isEstimate: Bool

    public var newBytes: Int64 { new.reduce(0) { $0 + $1.bytes } }

    /// Space left alone so the drive is never filled to the brim.
    public static func reserve(for bytes: Int64) -> Int64 {
        min(2_000_000_000, max(100_000_000, bytes / 50))
    }

    public func selection(_ scope: BackupScope) -> [PlannedAsset] {
        switch scope {
        case .everything: return new
        case .years(let years): return new.filter { years.contains($0.month.year) }
        case .oldestFitting:
            // All of them: the run itself keeps to the limit, because items that turn out to be only
            // in iCloud use no space. Undated photos go last.
            return new.filter { !$0.month.isUnknown } + new.filter { $0.month.isUnknown }
        }
    }

    /// About how many items a run limited to this many bytes will reach.
    public func countFitting(bytes: Int64) -> Int {
        var left = bytes
        return selection(.oldestFitting(bytes: bytes)).count { item in
            guard item.bytes <= left else { return false }
            left -= item.bytes
            return true
        }
    }

    public func verdict(for scope: BackupScope) -> FitVerdict {
        if case .oldestFitting(let limit) = scope { return verdict(bytes: min(limit, newBytes)) }
        return verdict(bytes: selection(scope).reduce(0) { $0 + $1.bytes })
    }

    public func verdict(bytes: Int64) -> FitVerdict {
        guard bytes > 0 else { return .fits }
        guard let freeBytes else { return .unknown }
        let needed = bytes + Self.reserve(for: bytes)
        if needed > freeBytes { return .tooLarge(missing: needed - freeBytes) }
        if isEstimate, bytes + bytes / 5 + Self.reserve(for: bytes) > freeBytes { return .tight }
        return .fits
    }

    /// The most to write to this drive in one go.
    public var fittingBytes: Int64 {
        guard let freeBytes else { return .max }
        var usable = freeBytes - Self.reserve(for: freeBytes)
        if isEstimate { usable = usable / 6 * 5 }
        return max(0, usable)
    }
}

/// Remembers which files Photos listed for an item, so that looking for new photos again is quick.
/// Only planning uses it. Copying and checking always ask Photos afresh.
public final class ListingCache: Sendable {
    private struct Entry { var modified: Date?; var adjusted: Date?; var files: AssetFiles }
    private let entries = Locked<[String: Entry]>([:])
    public init() {}

    func files(of asset: AssetSummary, from source: any PhotoSource) async throws -> AssetFiles {
        if let known = entries.with({ $0[asset.id] }), known.modified == asset.modificationDate,
           known.adjusted == asset.adjustmentDate { return known.files }
        let files = try await source.files(of: asset.id)
        if files.problem == nil, files.resources.allSatisfy({ $0.knownBytes != nil }) {
            entries.with { $0[asset.id] = Entry(modified: asset.modificationDate, adjusted: asset.adjustmentDate, files: files) }
        }
        return files
    }
}

/// Lists of the drive's folders, read once per run instead of asking about every file.
struct FolderIndex {
    private let volume: any BackupVolume
    private var folders: [String: [String: DriveEntry]] = [:]
    /// For each folder, the keys of numbered files such as "a (2).jpg" listed under "a.jpg".
    private var numbered: [String: [String: [String]]] = [:]

    init(volume: any BackupVolume) { self.volume = volume }

    mutating func entries(_ folder: String) throws -> [String: DriveEntry] {
        if let known = folders[folder] { return known }
        var found: [String: DriveEntry] = [:]
        numbered[folder] = [:]
        for entry in try volume.list(folder) {
            found[FileNaming.key(entry.name)] = entry
            noteNumber(entry.name, in: folder)
        }
        folders[folder] = found
        return found
    }

    private mutating func noteNumber(_ name: String, in folder: String) {
        if let base = FileNaming.base(name) { numbered[folder]?[base.key, default: []].append(FileNaming.key(name)) }
    }

    /// Files called `name`, or `name` with a number added.
    mutating func variants(of name: String, in folder: String) throws -> [DriveEntry] {
        let entries = try entries(folder), key = FileNaming.key(name)
        return ([key] + (numbered[folder]?[key] ?? []).sorted()).compactMap { entries[$0] }.filter(\.isFile)
    }

    /// A folder listing can come back incomplete, so a missing file is confirmed by asking directly.
    mutating func entry(at path: DrivePath) throws -> DriveEntry? {
        if let entry = try entries(path.folder)[FileNaming.key(path.name)] { return entry }
        guard let entry = try volume.entry(at: path) else { return nil }
        folders[path.folder]?[FileNaming.key(path.name)] = entry
        noteNumber(path.name, in: path.folder)
        return entry
    }

    mutating func add(_ path: DrivePath, bytes: Int64) throws {
        _ = try entries(path.folder)
        folders[path.folder]?[FileNaming.key(path.name)] = DriveEntry(name: path.name, bytes: bytes, isFile: true)
        noteNumber(path.name, in: path.folder)
    }

    mutating func hasAllFiles(of record: AssetRecord) throws -> Bool {
        guard !record.files.isEmpty else { return false }
        for file in record.files {
            guard let entry = try entry(at: file.path), entry.isFile, entry.bytes == file.bytes else { return false }
        }
        return true
    }
}
