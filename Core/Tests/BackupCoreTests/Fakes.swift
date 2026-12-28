import Foundation
@testable import BackupCore

final class FakeLibrary: PhotoSource, @unchecked Sendable {
    struct File { var type: Int; var role: ResourceRole; var name: String?; var data: Data; var raw = false }
    struct Entry { var summary: AssetSummary; var files: [File]; var problem: String?; var error: SourceError? }

    private let entries = Locked<[String: Entry]>([:])
    var reportsSizes = true
    /// Added to the sizes the library reports, as if it were wrong about them.
    var sizeError: Int64 = 0
    let listings = Locked(0)
    let streams = Locked(0)
    /// Runs before each chunk is delivered; used to stop or break things mid-file.
    var onChunk: (@Sendable () -> Void)?

    subscript(id: String) -> Entry? {
        get { entries.with { $0[id] } }
        set { entries.with { $0[id] = newValue } }
    }

    @discardableResult
    func add(_ id: String, _ date: String?, name: String = "IMG_0001.HEIC", data: Data? = nil,
             favorite: Bool = false, burst: String? = nil, extra: [File] = [], raw: Bool = false) -> Entry {
        let when = date.map(day)
        let entry = Entry(
            summary: AssetSummary(id: id, captureDate: when, modificationDate: when, isFavorite: favorite, burstID: burst),
            files: [File(type: 1, role: .original, name: name, data: data ?? Data("contents of \(id)".utf8), raw: raw)] + extra)
        self[id] = entry
        return entry
    }

    func remove(_ id: String) { entries.with { $0[id] = nil } }

    func assets() async throws -> [AssetSummary] { entries.with { $0.values.map(\.summary) } }

    func files(of assetID: String) async throws -> AssetFiles {
        listings.with { $0 += 1 }
        guard let entry = self[assetID] else { throw SourceError.assetMissing }
        return AssetFiles(resources: entry.files.enumerated().map { i, f in
            SourceResource(index: i, typeCode: f.type, role: f.role, filename: f.name, fallbackExtension: "jpg",
                           isRAW: f.raw, knownBytes: reportsSizes ? Int64(f.data.count) + sizeError : nil)
        }, problem: entry.problem)
    }

    func stream(_ resource: SourceResource, of assetID: String,
                receive: @escaping @Sendable (Data) throws -> Void) async throws {
        guard let entry = self[assetID] else { throw SourceError.assetMissing }
        if let error = entry.error { throw error }
        streams.with { $0 += 1 }
        let data = entry.files[resource.index].data
        var start = 0
        while start < data.count {
            onChunk?()
            let end = min(start + 1000, data.count)
            try receive(data.subdata(in: start..<end))
            start = end
        }
    }
}

/// A real folder with faults switched on at chosen moments.
final class FaultyVolume: BackupVolume, @unchecked Sendable {
    final class Partial: PartialFile, @unchecked Sendable {
        let inner: any PartialFile
        unowned let owner: FaultyVolume
        init(_ inner: any PartialFile, _ owner: FaultyVolume) { self.inner = inner; self.owner = owner }
        func write(_ data: Data) throws {
            try owner.step()
            if owner.corruptNextWrite {
                owner.corruptNextWrite = owner.corruptAlways
                var bad = Data(data); bad[bad.startIndex] ^= 1
                try inner.write(bad)
            } else { try inner.write(data) }
        }
        func finish(date: Date?) throws { try owner.step(); try inner.finish(date: date) }
        func discard() { if !owner.dead { inner.discard() } }
    }

    let disk: DiskVolume
    var free: Int64?
    /// Counts down on every write-side operation; at zero `failure` is thrown.
    var stepsUntilFailure: Int?
    var failure = VolumeError.disconnected
    var failsOnce = false
    var dead = false
    var corruptNextWrite = false
    var corruptAlways = false
    var tearManifest = false
    var fileReads = 0
    var largestFile: Int64?
    var blockBytes: Int64 = 1

    init(_ root: URL) { disk = DiskVolume(root: root) }

    func step() throws {
        if dead { throw VolumeError.disconnected }
        guard let left = stepsUntilFailure else { return }
        if left > 0 { stepsUntilFailure = left - 1; return }
        if failure == .disconnected { dead = true }
        if failsOnce { stepsUntilFailure = nil }
        throw failure
    }
    private func alive() throws { if dead { throw VolumeError.disconnected } }

    func freeBytes() throws -> Int64? { try alive(); return try free ?? disk.freeBytes() }
    func entry(at path: DrivePath) throws -> DriveEntry? { try alive(); return try disk.entry(at: path) }
    func list(_ folder: String) throws -> [DriveEntry] { try alive(); return try disk.list(folder) }
    func read(_ path: DrivePath) throws -> Data? { try alive(); return try disk.read(path) }
    func read(_ path: DrivePath, _ body: (Data) throws -> Void) throws { try alive(); try disk.read(path, body) }
    func digest(of path: DrivePath, progress: (Int64) throws -> Void) throws -> FileDigest {
        try alive(); fileReads += 1
        return try disk.digest(of: path, progress: progress)
    }
    func digest(ofPartial partial: any PartialFile, progress: (Int64) throws -> Void) throws -> FileDigest {
        try step()
        return try disk.digest(ofPartial: (partial as! Partial).inner, progress: progress)
    }
    func makePartial() throws -> any PartialFile { try step(); return Partial(try disk.makePartial(), self) }
    func publish(_ partial: any PartialFile, as path: DrivePath) throws {
        try step()
        try disk.publish((partial as! Partial).inner, as: path)
    }
    func appendPrivate(_ data: Data, to name: String, flush: Bool) throws {
        do { try step() } catch {
            if tearManifest, data.count > 10 { try disk.appendPrivate(data.prefix(data.count / 2), to: name, flush: false) }
            throw error
        }
        try disk.appendPrivate(data, to: name, flush: flush)
    }
    var savedFolders: [String] = []
    func saveFolder(_ folder: String) throws { try alive(); savedFolders.append(folder); try disk.saveFolder(folder) }
    func removeLeftoverPartials() throws { try alive(); try disk.removeLeftoverPartials() }
}

let utc: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}()

/// "2025-08-20" or "2025-08-20 23:30"
func day(_ text: String) -> Date {
    let n = text.split(whereSeparator: { "- :".contains($0) }).map { Int($0)! }
    return utc.date(from: DateComponents(year: n[0], month: n[1], day: n[2],
                                         hour: n.count > 3 ? n[3] : 12, minute: n.count > 4 ? n[4] : 0))!
}

/// A temporary "drive" plus helpers.
final class Bench {
    let root: URL
    let library = FakeLibrary()
    var volume: FaultyVolume

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("drive-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        volume = FaultyVolume(root)
    }
    deinit { try? FileManager.default.removeItem(at: root) }

    /// Opens the drive as if it had just been plugged in.
    func open() throws -> BackupDrive {
        volume = FaultyVolume(root)
        return try BackupDrive(volume: volume)
    }

    func engine(_ drive: BackupDrive, timeZone: TimeZone = utc.timeZone) -> BackupEngine {
        BackupEngine(source: library, drive: drive, timeZone: timeZone)
    }

    @discardableResult
    func backUp(_ drive: BackupDrive? = nil, scope: BackupScope = .everything) async throws -> BackupReport {
        let engine = engine(try drive ?? open())
        return await engine.run(try await engine.plan().selection(scope))
    }

    func put(_ path: String, _ data: Data) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }
    func get(_ path: String) -> Data? { try? Data(contentsOf: root.appendingPathComponent(path)) }

    /// Every visible file and its contents.
    func files() -> [String: Data] {
        var result: [String: Data] = [:]
        let paths = (FileManager.default.enumerator(atPath: root.path)?.allObjects as? [String]) ?? []
        for path in paths where !path.hasPrefix(PrivateFolder.name) {
            var isDirectory: ObjCBool = false
            _ = FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path, isDirectory: &isDirectory)
            if !isDirectory.boolValue { result[path] = get(path) }
        }
        return result
    }
    func leftovers() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: root.path + "/\(PrivateFolder.name)/unfinished")) ?? []
    }
    func manifest() -> URL { root.appendingPathComponent(PrivateFolder.name + "/" + PrivateFolder.manifest) }
}
