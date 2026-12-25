import Foundation

/// Lets the app stop a run from anywhere. The run ends cleanly after the current chunk of data.
public final class StopSignal: Sendable {
    private let flag = Locked(false)
    public init() {}
    public func stop() { flag.with { $0 = true } }
    public var isStopped: Bool { flag.with { $0 } }
    func check() throws { if isStopped { throw CancellationError() } }
}

public struct BackupProgress: Hashable, Sendable {
    public enum Phase: Hashable, Sendable { case scanning, copying, checking }
    public var phase: Phase
    public var done: Int
    public var total: Int
    /// 0 to 1. Always rises while data is moving, even if the size estimate was too low.
    public var fraction: Double
    /// All data read or written so far, including checking.
    public var bytesMoved: Int64

    public init(phase: Phase, done: Int, total: Int, fraction: Double, bytesMoved: Int64 = 0) {
        self.phase = phase
        self.done = done
        self.total = total
        self.fraction = fraction
        self.bytesMoved = bytesMoved
    }
}

public typealias ProgressHandler = @Sendable (BackupProgress) -> Void

public struct BackupReport: Hashable, Sendable {
    public enum Stop: Hashable, Sendable { case driveFull, driveDisconnected, driveTrouble, stoppedByUser, reachedLimit, photosNotResponding }
    public struct Failure: Hashable, Sendable {
        public var asset: String
        public var date: Date?
        public var reason: String
    }

    /// Assets with at least one file newly written.
    public var copied = 0
    public var copiedBytes: Int64 = 0
    /// Assets that turned out to be on the drive already, by comparing contents.
    public var recognized = 0
    /// Assets whose originals are only in iCloud.
    public var notOnPhone: [String] = []
    public var failures: [Failure] = []
    /// Copied, but Photos is missing part of the item, such as the video of a Live Photo.
    public var incomplete = 0
    /// Not reached because the run stopped early, or passed over because they did not fit.
    public var remaining = 0
    /// nil when the run went all the way through.
    public var stop: Stop?

    public init() {}
}

public final class BackupEngine: Sendable {
    private let source: any PhotoSource
    private let drive: BackupDrive
    private let calendar: Calendar
    private let progressInterval: Double
    private let listings: ListingCache
    private var volume: any BackupVolume { drive.volume }

    static let checkpointEvery = 50
    static let checkpointBytes: Int64 = 1_000_000_000
    static let maxTroubleInARow = 5
    /// Each takes a minute and a half, so this gives up after about 15 minutes.
    static let maxStallsInARow = 10

    public init(source: any PhotoSource, drive: BackupDrive, timeZone: TimeZone = .current, progressInterval: Double = 0.2,
                listings: ListingCache = ListingCache()) {
        self.listings = listings
        self.progressInterval = progressInterval
        self.source = source
        self.drive = drive
        // Folder names must not depend on the phone's calendar setting, such as Buddhist years.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        self.calendar = calendar
    }

    // MARK: Planning

    /// Works out what is new and how much space it needs. Writes nothing.
    public func plan(stop: StopSignal = StopSignal(), progress: ProgressHandler = { _ in }) async throws -> BackupPlan {
        let assets = try await source.assets().sorted {
            ($0.captureDate ?? .distantPast, $0.id) < ($1.captureDate ?? .distantPast, $1.id)
        }
        var index = FolderIndex(volume: volume)
        let block = volume.blockBytes
        var new: [PlannedAsset] = [], known: [AssetSummary] = [], incomplete: [AssetSummary] = [], years: [Int: YearSummary] = [:]
        var isEstimate = false, lastReport: ContinuousClock.Instant?

        for (position, asset) in assets.enumerated() {
            try stop.check()
            if lastReport.map({ ContinuousClock.now - $0 >= .seconds(progressInterval) }) ?? true {
                lastReport = .now
                progress(BackupProgress(phase: .scanning, done: position, total: assets.count,
                                        fraction: Double(position) / Double(max(1, assets.count))))
            }
            let record = drive.record(for: asset.id)
            let month = record?.month ?? CaptureMonth(date: asset.captureDate, calendar: calendar)
            var year = years[month.year] ?? YearSummary(year: month.year, total: 0, new: 0, newBytes: 0)
            year.total += 1

            if let record, try await isCurrent(record, asset, index: &index) {
                if record.isComplete { known.append(asset) } else { incomplete.append(asset) }
            } else {
                let size = try await newBytes(of: asset, month: month, block: block, mustCopy: record?.needsCopy == true, index: &index)
                isEstimate = isEstimate || size.isEstimate
                new.append(PlannedAsset(summary: asset, month: month, bytes: size.bytes))
                year.new += 1
                year.newBytes += size.bytes
            }
            years[month.year] = year
        }
        return BackupPlan(new: new, alreadyBackedUp: known, incomplete: incomplete,
                          years: years.values.sorted { $0.year > $1.year },
                          freeBytes: try volume.freeBytes(), isEstimate: isEstimate)
    }

    private func isCurrent(_ record: AssetRecord, _ asset: AssetSummary, index: inout FolderIndex) async throws -> Bool {
        guard record.needsCopy != true, record.matches(asset), try index.hasAllFiles(of: record) else { return false }
        if record.isComplete, record.isUntouched(asset) { return true }
        // Something about the item moved, or part of it was missing last time, so look closer.
        guard let files = try? await listings.files(of: asset, from: source) else { return true }
        return record.hasSameParts(as: files) && record.isComplete == (files.problem == nil)
    }

    private func newBytes(
        of asset: AssetSummary, month: CaptureMonth, block: Int64, mustCopy: Bool, index: inout FolderIndex
    ) async throws -> (bytes: Int64, isEstimate: Bool) {
        guard source.reportsSizes, let files = try? await listings.files(of: asset, from: source), !files.resources.isEmpty,
              files.resources.allSatisfy({ $0.knownBytes != nil })
        else { return (asset.roughBytes + 2 * block, true) }
        let entries = try index.entries(month.folder)
        var bytes: Int64 = 0
        for (resource, name) in zip(files.resources, FileNaming.names(for: files.resources)) {
            let size = resource.knownBytes ?? 0
            let probablyThere = entries[FileNaming.key(name)]?.bytes == size
            if mustCopy || !probablyThere { bytes += (size + block - 1) / block * block }
        }
        return (bytes, false)
    }

    // MARK: Copying

    /// Items that would take the run past `limit` bytes are passed over, so one large video does not keep
    /// smaller photos from being saved.
    public func run(
        _ assets: [PlannedAsset], limit: Int64 = .max, stop: StopSignal = StopSignal(), progress: @escaping ProgressHandler = { _ in }
    ) async -> BackupReport {
        var report = BackupReport()
        drive.forgetChecks()
        var index = FolderIndex(volume: volume)
        let block = volume.blockBytes
        var spaceUsed: Int64 = 0
        var trouble = 0, stalls = 0, tooBig = 0, folders = Set<String>(), sinceCheckpoint = 0, bytesSinceCheckpoint: Int64 = 0
        let meter = Meter(phase: .copying, sizes: assets.map(\.bytes), interval: progressInterval, report: progress)

        loop: for (position, asset) in assets.enumerated() {
            meter.begin(position)
            if asset.bytes > limit - spaceUsed {
                tooBig += 1
                meter.finish(position)
                continue
            }
            do {
                try stop.check()
                let flush = sinceCheckpoint + 1 >= Self.checkpointEvery || bytesSinceCheckpoint >= Self.checkpointBytes
                let (written, isComplete) = try await backUp(asset, index: &index, flush: flush, stop: stop, meter: meter) {
                    spaceUsed += ($0 + block - 1) / block * block
                }
                trouble = 0; stalls = 0
                folders.formUnion(drive.record(for: asset.summary.id)?.files.map(\.path.folder) ?? [])
                if !isComplete { report.incomplete += 1 }
                if let written {
                    report.copied += 1
                    report.copiedBytes += written
                    bytesSinceCheckpoint += written
                } else {
                    report.recognized += 1
                }
                sinceCheckpoint += 1
                if flush { sinceCheckpoint = 0; bytesSinceCheckpoint = 0 }
            } catch SourceError.notOnPhone {
                stalls = 0
                report.notOnPhone.append(asset.summary.id)
            } catch is CancellationError {
                report.stop = .stoppedByUser
            } catch VolumeError.full {
                report.stop = .driveFull
            } catch let error as VolumeError {
                if error == .disconnected || !drive.isStillConnected() {
                    report.stop = .driveDisconnected
                } else {
                    // The folder may have changed under us, so look again next time.
                    index = FolderIndex(volume: volume)
                    report.failures.append(.init(asset: asset.summary.id, date: asset.summary.captureDate, reason: Self.explain(error)))
                    // These concern single files; the drive itself is fine.
                    if ![.fileTooLarge, .notAFolder, .nameTaken].contains(error) { trouble += 1 }
                    if trouble >= Self.maxTroubleInARow { report.stop = .driveTrouble }
                }
            } catch is CopyMismatch {
                report.failures.append(.init(asset: asset.summary.id, date: asset.summary.captureDate,
                                             reason: "The copy on the drive did not match the original."))
                trouble += 1
                if trouble >= Self.maxTroubleInARow { report.stop = .driveTrouble }
            } catch {
                report.failures.append(.init(asset: asset.summary.id, date: asset.summary.captureDate, reason: Self.explain(error)))
                stalls = error as? SourceError == .stalled ? stalls + 1 : 0
                if stalls >= Self.maxStallsInARow { report.stop = .photosNotResponding }
            }
            if report.stop != nil {
                report.remaining = assets.count - position
                break loop
            }
            meter.finish(position)
        }

        report.remaining += tooBig
        if tooBig > 0, report.stop == nil { report.stop = .reachedLimit }

        do {
            try saveFolders(folders)
            try drive.checkpoint()
        } catch {
            if report.stop == nil || report.stop == .reachedLimit {
                report.stop = error as? VolumeError == .full ? .driveFull
                    : drive.isStillConnected() ? .driveTrouble : .driveDisconnected
            }
        }
        return report
    }

    /// Makes sure new file names have reached the drive, not only the files' contents.
    private func saveFolders(_ folders: Set<String>) throws {
        var all: Set<String> = [""]
        for folder in folders {
            var path = ""
            for part in folder.split(separator: "/") {
                path += (path.isEmpty ? "" : "/") + part
                all.insert(path)
            }
        }
        // The deepest first, so that a name is never saved before what it points to.
        for folder in all.sorted(by: { $0.count > $1.count }) { try volume.saveFolder(folder) }
    }

    private struct CopyMismatch: Error {}

    /// Returns the bytes written, or nil for them when every file was already on the drive.
    private func backUp(
        _ planned: PlannedAsset, index: inout FolderIndex, flush: Bool, stop: StopSignal, meter: Meter,
        wrote: (Int64) -> Void
    ) async throws -> (written: Int64?, isComplete: Bool) {
        let asset = planned.summary
        let files = try await source.files(of: asset.id)
        guard !files.resources.isEmpty else { throw SourceError.unreadable("Photos lists no files for this item.") }
        if let limit = volume.largestFile, files.resources.contains(where: { ($0.knownBytes ?? 0) > limit }) {
            throw VolumeError.fileTooLarge
        }

        let old = drive.record(for: asset.id)
        let folder = planned.month.folder
        let names = FileNaming.names(for: files.resources)
        var placed = [FileRecord?](repeating: nil, count: files.resources.count)

        // 1. Anything already on the drive with identical contents is reused.
        for (i, resource) in files.resources.enumerated() {
            let candidates = try existing(name: names[i], type: resource.typeCode, old: old,
                                          asset: asset, folder: folder, index: &index)
            guard !candidates.isEmpty else { continue }
            let wanted = try await digest(of: resource, asset: asset.id, stop: stop, meter: meter)
            for (path, entry) in candidates where entry.bytes == wanted.bytes {
                if try contents(path, stop: stop, meter: meter) == wanted {
                    placed[i] = Self.fileRecord(resource, path: path, digest: wanted)
                    break
                }
            }
        }

        // 2. The rest get names that are free, sharing one number so related files stay together.
        let missing = placed.indices.filter { placed[$0] == nil }
        var written: Int64 = 0
        // Next to its siblings: a new edit of "a (2).jpg" becomes "a_edited (2).jpg".
        var number = placed.indices.compactMap { i in
            placed[i].flatMap { FileNaming.number(of: $0.path.name, for: names[i]) }
        }.first ?? 1
        func isFree(_ number: Int) throws -> Bool {
            for i in missing {
                let path = try Self.path(folder, FileNaming.numbered(names[i], number))
                if try index.entry(at: path) != nil { return false }
            }
            return true
        }
        while try !isFree(number) { number += 1 }

        // 3. Copy, read back, compare, and only then give the file its real name.
        for i in missing {
            let resource = files.resources[i]
            let (partial, digest) = try await copy(resource, of: asset, stop: stop, meter: meter)
            var path = try Self.path(folder, FileNaming.numbered(names[i], number))
            var attempt = number
            while true {
                do {
                    try volume.publish(partial, as: path)
                    break
                } catch VolumeError.nameTaken where attempt < number + 100 {
                    attempt += 1
                    path = try Self.path(folder, FileNaming.numbered(names[i], attempt))
                } catch {
                    partial.discard()
                    throw error
                }
            }
            try index.add(path, bytes: digest.bytes)
            placed[i] = Self.fileRecord(resource, path: path, digest: digest)
            written += digest.bytes
            wrote(digest.bytes)
        }

        let record = AssetRecord(
            asset: asset.id, month: planned.month, captureDate: asset.captureDate,
            modificationDate: asset.modificationDate, adjustmentDate: asset.adjustmentDate,
            isComplete: files.problem == nil, files: placed.compactMap { $0 },
            savedAt: Date(), isFavorite: asset.isFavorite, latitude: asset.latitude, longitude: asset.longitude)
        try drive.save(record, flush: flush)
        return (missing.isEmpty ? nil : written, record.isComplete)
    }

    /// Files that could be this one: where it was saved before, and same-named files in its month.
    private func existing(
        name: String, type: Int, old: AssetRecord?, asset: AssetSummary, folder: String, index: inout FolderIndex
    ) throws -> [(DrivePath, DriveEntry)] {
        var result: [(DrivePath, DriveEntry)] = []
        for file in old?.files ?? [] where file.typeCode == type {
            if let entry = try index.entry(at: file.path), entry.isFile {
                // The drive may spell accents differently from the list.
                result.append((DrivePath(file.path.folder + "/" + entry.name) ?? file.path, entry))
            }
        }
        // A different time zone can move a photo taken near midnight into the neighbouring month.
        var folders = [folder]
        if let date = asset.captureDate {
            for shift in [-26.0, 26.0] {
                let near = CaptureMonth(date: date.addingTimeInterval(shift * 3600), calendar: calendar).folder
                if !folders.contains(near) { folders.append(near) }
            }
        }
        for folder in folders {
            for entry in try index.variants(of: name, in: folder) {
                if let path = DrivePath(folder + "/" + entry.name), !result.contains(where: { $0.0 == path }) {
                    result.append((path, entry))
                }
            }
        }
        return result
    }

    private func copy(
        _ resource: SourceResource, of asset: AssetSummary, stop: StopSignal, meter: Meter
    ) async throws -> (any PartialFile, FileDigest) {
        for attempt in 1...2 {
            // Made when the first data arrives: items kept only in iCloud never get that far.
            let started = Locked<(any PartialFile)?>(nil)
            let volume = volume
            let begin: @Sendable () throws -> any PartialFile = {
                try started.with { file in
                    if let file { return file }
                    let new = try volume.makePartial()
                    file = new
                    return new
                }
            }
            do {
                let hasher = Locked(StreamHasher())
                try await source.stream(resource, of: asset.id) { chunk in
                    try stop.check()
                    guard !chunk.isEmpty else { return }
                    try begin().write(chunk)
                    hasher.with { $0.update(chunk) }
                    meter.moved(Int64(chunk.count))
                }
                try stop.check()
                let original = hasher.with { $0.digest() }
                try Self.refuseEmpty(resource, original)
                let partial = try begin()
                try partial.finish(date: asset.captureDate)
                let copy = try volume.digest(ofPartial: partial) {
                    try stop.check()
                    meter.moved($0)
                }
                if copy == original { return (partial, original) }
                if attempt == 2 { throw CopyMismatch() }
                partial.discard()
            } catch {
                started.with { $0 }?.discard()
                throw error
            }
        }
        throw CopyMismatch()
    }

    private func digest(
        of resource: SourceResource, asset: String, stop: StopSignal, meter: Meter?
    ) async throws -> FileDigest {
        let hasher = Locked(StreamHasher())
        try await source.stream(resource, of: asset) { chunk in
            try stop.check()
            hasher.with { $0.update(chunk) }
            meter?.moved(Int64(chunk.count))
        }
        let digest = hasher.with { $0.digest() }
        try Self.refuseEmpty(resource, digest)
        return digest
    }

    /// A photo or video without any contents means Photos failed without saying so.
    private static func refuseEmpty(_ resource: SourceResource, _ digest: FileDigest) throws {
        if digest.bytes == 0, resource.role == .original || resource.role == .edited {
            throw SourceError.unreadable("Photos delivered an empty file for this item.")
        }
    }

    /// Like `onDrive`, but a file that cannot be read simply does not count as a copy.
    private func contents(_ path: DrivePath, stop: StopSignal, meter: Meter) throws -> FileDigest? {
        do { return try onDrive(path, stop: stop, meter: meter) } catch VolumeError.io {
            guard drive.isStillConnected() else { throw VolumeError.disconnected }
            return nil
        }
    }

    /// The contents of a file on the drive, read at most once per run or review.
    private func onDrive(_ path: DrivePath, stop: StopSignal, meter: Meter?) throws -> FileDigest {
        if let known = drive.checkedDigest(path) { return known }
        let digest = try volume.digest(of: path) {
            try stop.check()
            meter?.moved($0)
        }
        try drive.markChecked(path, digest)
        return digest
    }

    private static func fileRecord(_ resource: SourceResource, path: DrivePath, digest: FileDigest) -> FileRecord {
        FileRecord(path: path, bytes: digest.bytes, sha256: digest.sha256, typeCode: resource.typeCode,
                   role: resource.role, originalName: resource.filename)
    }

    private static func path(_ folder: String, _ name: String) throws -> DrivePath {
        guard let path = DrivePath(folder + "/" + name) else { throw SourceError.unreadable("Unusable file name.") }
        return path
    }

    static func explain(_ error: any Error) -> String {
        switch error {
        case VolumeError.fileTooLarge:
            "This file is too large for the drive's format (FAT32 allows up to 4 GB). Use a drive formatted as exFAT."
        case VolumeError.notAFolder: "A file on the drive is in the way of a year or month folder."
        case VolumeError.nameTaken: "Another file already has this name."
        case VolumeError.io(let code, let action): "The drive reported a problem (could not \(action), code \(code))."
        case SourceError.assetMissing: "This item was removed from Photos during the backup."
        case SourceError.stalled: "Photos stopped responding while reading this item."
        case SourceError.unreadable(let text): text
        default: "Photos could not read this item (\((error as NSError).domain) \((error as NSError).code))."
        }
    }

    // MARK: Deciding what may be removed from the phone

    /// Finds photos that can be deleted from the phone because a proven copy is on this drive now.
    /// Every copy is read back in full, even if it was just written: some faulty or fake drives accept
    /// data and only lose it once more has been written. The phone's files are read again too, because
    /// nothing guarantees that Photos moves a date whenever it replaces a file.
    /// Stopping early returns what was proven so far. Deletes nothing.
    public func reviewDeletion(
        years: Set<Int>? = nil, stop: StopSignal = StopSignal(), progress: @escaping ProgressHandler = { _ in }
    ) async throws -> DeletionReview {
        guard drive.isStillConnected() else { throw VolumeError.disconnected }
        drive.forgetChecks()
        let all = try await source.assets()
        let candidates = all.filter { asset in
            guard let years else { return true }
            let month = drive.record(for: asset.id)?.month ?? CaptureMonth(date: asset.captureDate, calendar: calendar)
            return years.contains(month.year)
        }
        var review = DeletionReview()
        var ready: [String: DeletionReview.Item] = [:]
        var order: [String] = []
        let meter = Meter(phase: .checking,
                          sizes: candidates.map { drive.record(for: $0.id)?.bytes ?? 0 }, interval: progressInterval, report: progress)

        var stalls = 0
        for (position, asset) in candidates.enumerated() {
            meter.begin(position)
            let verdict: KeepReason?
            do {
                try stop.check()
                verdict = try await reasonToKeep(asset, stop: stop, meter: meter)
            } catch is CancellationError {
                review.notChecked = candidates.count - position
                break
            } catch SourceError.stalled {
                stalls += 1
                review.kept[.unreadable, default: 0] += 1
                meter.finish(position)
                if stalls < Self.maxStallsInARow { continue }
                review.notChecked = candidates.count - position - 1
                review.photosNotResponding = true
                break
            }
            // Favourites and items without a copy say nothing about whether Photos answers.
            if ![.favorite, .protectedByPhotos, .notBackedUp].contains(verdict) { stalls = 0 }
            if let reason = verdict {
                review.kept[reason, default: 0] += 1
                if [.damagedOnDrive, .missingFromDrive, .changedSinceBackup].contains(reason),
                   var record = drive.record(for: asset.id), record.needsCopy != true {
                    record.needsCopy = true
                    // On a full drive the note is lost, but the item is kept either way.
                    do { try drive.save(record, flush: false) } catch VolumeError.full {}
                }
            } else {
                ready[asset.id] = .init(summary: asset, bytes: drive.record(for: asset.id)?.bytes ?? 0)
                order.append(asset.id)
            }
            meter.finish(position)
        }

        // Deleting one frame of a burst might take the others with it, so it is all or nothing.
        for asset in Self.brokenBursts(all: all, ready: Set(order)) {
            if ready.removeValue(forKey: asset) != nil { review.kept[.partOfKeptBurst, default: 0] += 1 }
        }
        review.ready = order.compactMap { ready[$0] }
        try saveFolders(Set(review.ready.flatMap { drive.record(for: $0.summary.id)?.files.map(\.path.folder) ?? [] }))
        do { try drive.checkpoint() } catch VolumeError.full {}
        return review
    }

    /// The last check, right before asking iOS to delete. Returns only what is still safe.
    public func confirmDeletion(_ items: [DeletionReview.Item]) async throws -> [DeletionReview.Item] {
        guard drive.isStillConnected() else { throw VolumeError.disconnected }
        let all = try await source.assets()
        let now = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var safe: [DeletionReview.Item] = []
        for item in items {
            guard let asset = now[item.summary.id], !asset.isFavorite, asset.canDelete,
                  AssetRecord.same(asset.modificationDate, item.summary.modificationDate),
                  AssetRecord.same(asset.adjustmentDate, item.summary.adjustmentDate),
                  let record = drive.record(for: asset.id), !record.files.isEmpty, try record.files.allSatisfy(drive.isProven)
            else { continue }
            safe.append(item)
        }
        let broken = Self.brokenBursts(all: all, ready: Set(safe.map(\.summary.id)))
        return safe.filter { !broken.contains($0.summary.id) }
    }

    private func reasonToKeep(_ asset: AssetSummary, stop: StopSignal, meter: Meter) async throws -> KeepReason? {
        if asset.isFavorite { return .favorite }
        if !asset.canDelete { return .protectedByPhotos }
        guard let record = drive.record(for: asset.id), !record.files.isEmpty else { return .notBackedUp }
        guard record.isComplete else { return .incomplete }
        guard record.needsCopy != true, record.matches(asset) else { return .changedSinceBackup }

        let files: AssetFiles
        do { files = try await source.files(of: asset.id) } catch { return .unreadable }
        guard files.problem == nil, !files.resources.isEmpty else { return .incomplete }
        guard record.hasSameParts(as: files) else { return .changedSinceBackup }

        var current: [String] = [], sizesAgree = true
        for resource in files.resources {
            do {
                let digest = try await digest(of: resource, asset: asset.id, stop: stop, meter: meter)
                current.append("\(resource.typeCode):\(digest.sha256)")
                if resource.role == .original || resource.role == .edited, let known = resource.knownBytes, known != digest.bytes {
                    sizesAgree = false
                }
            } catch let error as CancellationError { throw error } catch SourceError.stalled {
                throw SourceError.stalled
            } catch SourceError.notOnPhone {
                return .onlyInICloud
            } catch { return .unreadable }
        }
        guard current.sorted() == record.files.map({ "\($0.typeCode):\($0.sha256)" }).sorted()
        else { return .changedSinceBackup }
        // Photos says the file is larger or smaller than what it delivers, so part of it may be missing.
        guard sizesAgree else { return .sizeUnclear }

        for file in record.files {
            do {
                guard let entry = try volume.entry(at: file.path), entry.isFile, entry.bytes == file.bytes
                else { return .missingFromDrive }
                guard try onDrive(file.path, stop: stop, meter: meter) == file.digest else { return .damagedOnDrive }
            } catch VolumeError.io {
                guard drive.isStillConnected() else { throw VolumeError.disconnected }
                return .damagedOnDrive
            }
        }

        // The contents are the same, but a date, place or favourite may have been changed in Photos.
        if !record.isUntouched(asset) {
            var updated = record
            updated.captureDate = asset.captureDate
            updated.modificationDate = asset.modificationDate
            updated.isFavorite = asset.isFavorite
            updated.latitude = asset.latitude
            updated.longitude = asset.longitude
            do { try drive.save(updated, flush: false) } catch VolumeError.full { return .noRoomForDetails }
        }
        // iOS has a bug where deleting RAW photos can hang and block every later deletion. This comes last,
        // so that the user is only told to remove photos whose copies are proven.
        return files.resources.contains(where: \.isRAW) ? .raw : nil
    }

    private static func brokenBursts(all: [AssetSummary], ready: Set<String>) -> Set<String> {
        var broken = Set<String>()
        for (burst, frames) in Dictionary(grouping: all, by: \.burstID) where burst != nil {
            if !frames.allSatisfy({ ready.contains($0.id) }) { broken.formUnion(frames.map(\.id)) }
        }
        return broken
    }
}

public enum KeepReason: String, Hashable, Sendable, CaseIterable {
    case favorite, notBackedUp, changedSinceBackup, incomplete, unreadable, onlyInICloud, sizeUnclear
    case missingFromDrive, damagedOnDrive, noRoomForDetails, raw, partOfKeptBurst, protectedByPhotos
}

public struct DeletionReview: Sendable {
    public struct Item: Hashable, Sendable {
        public var summary: AssetSummary
        public var bytes: Int64
    }

    public var ready: [Item] = []
    public var kept: [KeepReason: Int] = [:]
    /// Not reached because the check was stopped.
    public var notChecked = 0
    /// The check ended early because Photos delivered nothing for many items in a row.
    public var photosNotResponding = false
    public var readyBytes: Int64 { ready.reduce(0) { $0 + $1.bytes } }
}

/// Turns moved bytes into steady progress. Each asset counts for its expected size, twice, because
/// every byte is copied and then read back.
final class Meter: Sendable {
    private struct State {
        var position = 0
        var weightBefore = 0.0
        var movedInAsset = 0.0
        var movedTotal: Int64 = 0
        var lastReport: ContinuousClock.Instant?
    }

    private let phase: BackupProgress.Phase
    private let weights: [Double]
    private let totalWeight: Double
    private let interval: Duration
    private let report: ProgressHandler
    private let state = Locked(State())

    init(phase: BackupProgress.Phase, sizes: [Int64], interval: Double, report: @escaping ProgressHandler) {
        self.interval = .seconds(interval)
        self.phase = phase
        // A small floor lets tiny or unknown items count too.
        weights = sizes.map { Double(max($0, 50_000)) * 2 }
        totalWeight = max(1, weights.reduce(0, +))
        self.report = report
    }

    func begin(_ position: Int) { state.with { $0.position = position; $0.movedInAsset = 0 } }

    func moved(_ bytes: Int64) {
        let update: BackupProgress? = state.with {
            $0.movedInAsset += Double(bytes)
            $0.movedTotal += bytes
            return dueReport(&$0)
        }
        if let update { report(update) }
    }

    func finish(_ position: Int) {
        let update = state.with { state -> BackupProgress? in
            state.weightBefore += weights[position]
            state.movedInAsset = 0
            state.position = position + 1
            return position + 1 == weights.count ? progress(state) : dueReport(&state)
        }
        if let update { report(update) }
    }

    /// A few updates per second are plenty, and more would keep the screen's thread busy.
    private func dueReport(_ state: inout State) -> BackupProgress? {
        let now = ContinuousClock.now
        if let last = state.lastReport, now - last < interval { return nil }
        state.lastReport = now
        return progress(state)
    }

    private func progress(_ state: State) -> BackupProgress {
        var inside = 0.0
        if state.position < weights.count, state.movedInAsset > 0 {
            let share = state.movedInAsset / weights[state.position]
            // Past 90% of the estimate, approach the end without reaching it.
            inside = weights[state.position] * (share < 0.9 ? share : 1 - 0.1 / (0.1 + share))
        }
        return BackupProgress(phase: phase, done: state.position, total: weights.count,
                              fraction: min(1, (state.weightBefore + inside) / totalWeight),
                              bytesMoved: state.movedTotal)
    }
}
