import Foundation

/// Which photos a run covers.
public enum BackupScope: Hashable, Sendable {
    case everything
    /// Year 0 stands for photos without a date.
    case years(Set<Int>)
    /// The oldest photos first, stopping before this many bytes are used.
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
        case .oldestFitting(let limit):
            var left = limit
            // Undated photos sort first but are the least useful, so they go last here.
            let ordered = new.filter { !$0.month.isUnknown } + new.filter { $0.month.isUnknown }
            return Array(ordered.prefix { asset in
                left -= asset.bytes
                return left >= 0
            })
        }
    }

    public func verdict(for scope: BackupScope) -> FitVerdict {
        verdict(bytes: selection(scope).reduce(0) { $0 + $1.bytes })
    }

    public func verdict(bytes: Int64) -> FitVerdict {
        guard bytes > 0 else { return .fits }
        guard let freeBytes else { return .unknown }
        let needed = bytes + Self.reserve(for: bytes)
        if needed > freeBytes { return .tooLarge(missing: needed - freeBytes) }
        if isEstimate, bytes + bytes / 5 + Self.reserve(for: bytes) > freeBytes { return .tight }
        return .fits
    }

    /// The largest amount worth starting with on this drive.
    public var fittingScope: BackupScope {
        guard let freeBytes else { return .everything }
        var usable = freeBytes - Self.reserve(for: freeBytes)
        if isEstimate { usable = usable / 6 * 5 }
        return .oldestFitting(bytes: max(0, usable))
    }
}

/// Lists of the drive's folders, read once per run instead of asking about every file.
struct FolderIndex {
    private let volume: any BackupVolume
    private var folders: [String: [String: DriveEntry]] = [:]

    init(volume: any BackupVolume) { self.volume = volume }

    mutating func entries(_ folder: String) throws -> [String: DriveEntry] {
        if let known = folders[folder] { return known }
        var found: [String: DriveEntry] = [:]
        for entry in try volume.list(folder) { found[FileNaming.key(entry.name)] = entry }
        folders[folder] = found
        return found
    }

    /// A folder listing can come back incomplete, so a missing file is confirmed by asking directly.
    mutating func entry(at path: DrivePath) throws -> DriveEntry? {
        if let entry = try entries(path.folder)[FileNaming.key(path.name)] { return entry }
        guard let entry = try volume.entry(at: path) else { return nil }
        folders[path.folder]?[FileNaming.key(path.name)] = entry
        return entry
    }

    mutating func add(_ path: DrivePath, bytes: Int64) throws {
        _ = try entries(path.folder)
        folders[path.folder]?[FileNaming.key(path.name)] = DriveEntry(name: path.name, bytes: bytes, isFile: true)
    }

    mutating func hasAllFiles(of record: AssetRecord) throws -> Bool {
        guard !record.files.isEmpty else { return false }
        for file in record.files {
            guard let entry = try entry(at: file.path), entry.isFile, entry.bytes == file.bytes else { return false }
        }
        return true
    }
}
