import Foundation

public struct FileRecord: Hashable, Codable, Sendable {
    public var path: DrivePath
    public var bytes: Int64
    public var sha256: String
    public var typeCode: Int
    public var role: ResourceRole
    /// The name the file had on the phone.
    public var originalName: String?

    public var digest: FileDigest { FileDigest(sha256: sha256, bytes: bytes) }
}

/// Proof that every file of one asset was copied to the drive and read back correctly.
public struct AssetRecord: Hashable, Codable, Sendable {
    public var asset: String
    public var month: CaptureMonth
    public var captureDate: Date?
    public var modificationDate: Date?
    public var adjustmentDate: Date?
    /// False when Photos did not list files that should exist. Such an asset is never deleted.
    public var isComplete: Bool
    /// Set when a check found the copy damaged or outdated, so the next backup saves it again.
    public var needsCopy: Bool?
    public var files: [FileRecord]
    public var savedAt: Date
    // Kept because these live in the photo library and are not always inside the files.
    public var isFavorite: Bool
    public var latitude: Double?
    public var longitude: Double?

    public var bytes: Int64 { files.reduce(0) { $0 + $1.bytes } }

    /// Whether the picture itself is unchanged since it was saved, judging by what Photos reports.
    func matches(_ asset: AssetSummary) -> Bool {
        Self.same(adjustmentDate, asset.adjustmentDate)
    }

    func isUntouched(_ asset: AssetSummary) -> Bool {
        matches(asset) && Self.same(modificationDate, asset.modificationDate)
    }

    /// Whether Photos still lists the same kinds of files. Names are ignored: iOS reports them
    /// differently between versions.
    func hasSameParts(as files: AssetFiles) -> Bool {
        files.resources.map(\.typeCode).sorted() == self.files.map(\.typeCode).sorted()
    }

    static func same(_ a: Date?, _ b: Date?) -> Bool {
        switch (a, b) {
        case (nil, nil): true
        case let (a?, b?): abs(a.timeIntervalSince(b)) < 0.01
        default: false
        }
    }
}

struct DriveMarker: Codable {
    var id: UUID
    var format: Int
    var created: Date
}

/// An opened backup folder: the drive, its identity and the list of what is on it.
///
/// The list is an append-only text file on the drive with one JSON record per line. A torn last line
/// after a pulled cable is ignored, and losing the list entirely only costs time: existing files are
/// then recognised by comparing contents.
public final class BackupDrive: @unchecked Sendable {
    public static let currentFormat = 1

    public let volume: any BackupVolume
    public let id: UUID
    public let created: Date

    private struct State {
        var records: [String: AssetRecord] = [:]
        /// Files read back from the drive during the current run or check, and how they looked then.
        var checked: [String: (digest: FileDigest, entry: DriveEntry)] = [:]
        var needsNewline = false
    }
    private let state: Locked<State>

    public enum OpenError: Error, Equatable, Sendable { case madeByNewerVersion }

    /// Opens the backup in `volume`, creating it if this is a new folder.
    public init(volume: any BackupVolume, now: Date = Date()) throws {
        self.volume = volume
        let markerPath = DrivePath(PrivateFolder.name + "/" + PrivateFolder.marker)!
        let decoder = Self.decoder

        let markerData = try volume.read(markerPath)
        let markers = Self.lines(markerData ?? Data()).compactMap { try? decoder.decode(DriveMarker.self, from: $0) }
        if let marker = markers.first {
            guard marker.format <= Self.currentFormat else { throw OpenError.madeByNewerVersion }
            id = marker.id
            created = marker.created
        } else {
            let marker = DriveMarker(id: UUID(), format: Self.currentFormat, created: now)
            var data = Data()
            if let markerData, !markerData.isEmpty { data.append(0x0A) }
            data.append(try Self.encoder.encode(marker))
            data.append(0x0A)
            try volume.appendPrivate(data, to: PrivateFolder.marker, flush: true)
            id = marker.id
            created = marker.created
        }

        var loaded = State()
        let manifest = try volume.read(DrivePath(PrivateFolder.name + "/" + PrivateFolder.manifest)!) ?? Data()
        for line in Self.lines(manifest) {
            guard let record = try? decoder.decode(AssetRecord.self, from: line) else { continue }
            loaded.records[record.asset] = record
        }
        loaded.needsNewline = !manifest.isEmpty && manifest.last != 0x0A
        state = Locked(loaded)
        try volume.removeLeftoverPartials()
    }

    public func record(for assetID: String) -> AssetRecord? { state.with { $0.records[assetID] } }
    public var recordCount: Int { state.with { $0.records.count } }
    /// How many different photos and videos there are. After a phone is restored, one can have several records.
    public var itemCount: Int { Set(records.compactMap { $0.files.first?.path }).count }
    public var records: [AssetRecord] { state.with { Array($0.records.values) } }

    func save(_ record: AssetRecord, flush: Bool) throws {
        try state.with { state in
            var data = Data()
            if state.needsNewline { data.append(0x0A) }
            data.append(try Self.encoder.encode(record))
            data.append(0x0A)
            // Until the write succeeds, assume it may have left half a line behind.
            state.needsNewline = true
            try volume.appendPrivate(data, to: PrivateFolder.manifest, flush: flush)
            state.needsNewline = false
            state.records[record.asset] = record
        }
    }

    /// Makes sure everything written so far has really reached the drive.
    func checkpoint() throws {
        try volume.appendPrivate(Data(), to: PrivateFolder.manifest, flush: true)
    }

    /// Checks only count within one run or review: in between, the drive may have been elsewhere.
    func forgetChecks() { state.with { $0.checked = [:] } }

    func markChecked(_ path: DrivePath, _ digest: FileDigest) throws {
        guard let entry = try volume.entry(at: path) else { return }
        state.with { $0.checked[path.text] = (digest, entry) }
    }

    func checkedDigest(_ path: DrivePath) -> FileDigest? {
        state.with { $0.checked[path.text]?.digest }
    }

    /// Whether the file matched its record when it was read, and has not been touched since.
    func isProven(_ file: FileRecord) throws -> Bool {
        guard let checked = state.with({ $0.checked[file.path.text] }) else { return false }
        return try checked.digest == file.digest && volume.entry(at: file.path) == checked.entry
    }

    /// Whether this is still the same drive, with the same backup on it.
    public func isStillConnected() -> Bool {
        let path = DrivePath(PrivateFolder.name + "/" + PrivateFolder.marker)!
        guard let data = try? volume.read(path) else { return false }
        return Self.lines(data).contains { (try? Self.decoder.decode(DriveMarker.self, from: $0))?.id == id }
    }

    private static func lines(_ data: Data) -> [Data] {
        data.split(separator: 0x0A).map { Data($0) }
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }
}

/// Finds or creates the app's own folder inside whatever the user picked.
public enum BackupFolder {
    public static let defaultName = "Photo Backup"

    public enum LocateError: Error, Equatable, Sendable { case insideBackup }

    /// Returns the picked folder itself if it already is a backup. Otherwise uses "Photo Backup"
    /// inside it, or "Photo Backup 2" and so on when that name belongs to something else.
    public static func locate(in picked: URL) throws -> URL {
        if let found = existing(in: picked) { return found }
        if isInsideBackup(picked) { throw LocateError.insideBackup }
        // The user picked our folder itself, but its hidden part is gone.
        if isOurName(picked.lastPathComponent), looksLikeOurs(picked) { return picked }
        for number in 1...99 {
            let name = number == 1 ? defaultName : "\(defaultName) \(number)"
            let candidate = picked.appendingPathComponent(name, isDirectory: true)
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory) {
                if isDirectory.boolValue, looksLikeOurs(candidate) { return candidate }
                continue
            }
            try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: false)
            return candidate
        }
        throw VolumeError.nameTaken
    }

    /// A backup that is already there, without creating anything.
    public static func existing(in picked: URL) -> URL? {
        if isBackup(picked) { return picked }
        let usual = (1...99).lazy
            .map { picked.appendingPathComponent($0 == 1 ? defaultName : "\(defaultName) \($0)", isDirectory: true) }
            .first(where: isBackup)
        if let usual { return usual }
        // It may have been renamed on a computer.
        return ((try? FileManager.default.contentsOfDirectory(atPath: picked.path)) ?? []).lazy
            .filter { !$0.hasPrefix(".") }.sorted()
            .map { picked.appendingPathComponent($0, isDirectory: true) }
            .first(where: isBackup)
    }

    /// One of our year or month folders, where a second backup must not be started.
    private static func isInsideBackup(_ picked: URL) -> Bool {
        let parts = Array(picked.standardizedFileURL.pathComponents.suffix(3))
        if parts.count >= 2, isOurName(parts[parts.count - 2]), isYear(parts[parts.count - 1]) { return true }
        return parts.count == 3 && isOurName(parts[0]) && isYear(parts[1]) && isMonth(parts[2])
    }

    private static func isYear(_ name: String) -> Bool {
        name == CaptureMonth.unknown.folder || (name.count == 4 && name.allSatisfy(\.isNumber))
    }

    private static func isMonth(_ name: String) -> Bool { name.count == 2 && (1...12).contains(Int(name) ?? 0) }

    static func isBackup(_ folder: URL) -> Bool {
        let marker = folder.appendingPathComponent(PrivateFolder.name).appendingPathComponent(PrivateFolder.marker)
        return FileManager.default.fileExists(atPath: marker.path)
    }

    private static func isOurName(_ name: String) -> Bool {
        name == defaultName || (name.hasPrefix(defaultName + " ") && Int(name.dropFirst(defaultName.count + 1)) != nil)
    }

    /// A backup whose hidden folder was removed: nothing but year folders holding month folders, or empty.
    private static func looksLikeOurs(_ folder: URL) -> Bool {
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: folder.path) else { return false }
        return names.filter { !$0.hasPrefix(".") }.allSatisfy { year in
            guard isYear(year) else { return false }
            let path = folder.path + "/" + year
            // Loose files are ignored: a stray one must not lead to a second full backup.
            return ((try? manager.contentsOfDirectory(atPath: path)) ?? []).allSatisfy { name in
                var isDirectory: ObjCBool = false
                _ = manager.fileExists(atPath: path + "/" + name, isDirectory: &isDirectory)
                return !isDirectory.boolValue || name.hasPrefix(".") || isMonth(name)
            }
        }
    }
}
