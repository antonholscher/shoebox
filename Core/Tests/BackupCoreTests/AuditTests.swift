import Foundation
import Testing
@testable import BackupCore

/// Cases found by reviewing the app rather than by using it.
@Suite struct AuditTests {
    @Test func contentsReplacedWithoutANewDateAreNotOffered() async throws {
        let b = try Bench()
        b.library.add("a", "2025-08-20", data: Data("quick version".utf8))
        let drive = try b.open()
        try await b.backUp(drive)
        b.library["a"]!.files[0].data = Data("final version".utf8)
        let review = try await b.engine(drive).reviewDeletion()
        #expect(review.ready.isEmpty && review.kept == [.changedSinceBackup: 1])
        #expect(try await b.backUp(drive).copied == 1)
        #expect(try await b.engine(drive).reviewDeletion().ready.count == 1)
    }

    @Test func emptyFilesFromPhotosAreNeverACopy() async throws {
        let b = try Bench()
        b.library.add("a", "2025-08-20", data: Data())
        let drive = try b.open()
        let report = try await b.backUp(drive)
        #expect(report.failures.count == 1 && report.copied == 0)
        #expect(b.files().isEmpty && b.leftovers().isEmpty)
        #expect(try await b.engine(drive).reviewDeletion().ready.isEmpty)
    }

    @Test func emptyEditDataIsFine() async throws {
        let b = try Bench()
        b.library.add("a", "2025-08-20", extra: [.init(type: 7, role: .editData, name: "Adjustments.plist", data: Data())])
        #expect(try await b.backUp().copied == 1)
        #expect(b.files().count == 2)
    }

    @Test func aSizePhotosDisagreesWithIsCopiedButKept() async throws {
        let b = try Bench()
        b.library.add("a", "2025-08-20")
        b.library.sizeError = 10
        let drive = try b.open()
        #expect(try await b.backUp(drive).copied == 1)
        #expect(try await b.engine(drive).reviewDeletion().kept == [.sizeUnclear: 1])
    }

    @Test func rawIsOnlyCalledSafeWhenItsCopyIs() async throws {
        let b = try Bench()
        b.library.add("a", "2025-08-20", name: "IMG_0001.DNG", data: Data("raw".utf8), raw: true)
        let drive = try b.open()
        try await b.backUp(drive)
        #expect(try await b.engine(drive).reviewDeletion().kept == [.raw: 1])
        try b.put("2025/08/IMG_0001.DNG", Data("bad".utf8))
        #expect(try await b.engine(drive).reviewDeletion().kept == [.damagedOnDrive: 1])
    }

    @Test func offloadedOriginalsAreKept() async throws {
        let b = try Bench()
        b.library.add("a", "2025-08-20")
        let drive = try b.open()
        try await b.backUp(drive)
        b.library["a"]!.error = .notOnPhone
        #expect(try await b.engine(drive).reviewDeletion().kept == [.onlyInICloud: 1])
    }

    @Test func aLargeOldVideoDoesNotBlockWhatFits() async throws {
        let b = try Bench()
        b.library.add("video", "2010-01-01", name: "V.MOV", data: Data(repeating: 1, count: 5000))
        for i in 1...4 { b.library.add("p\(i)", "2020-01-0\(i)", name: "P\(i).HEIC", data: Data(repeating: UInt8(i), count: 100)) }
        let engine = b.engine(try b.open()), plan = try await engine.plan()
        #expect(plan.countFitting(bytes: 1000) == 4)
        let report = await engine.run(plan.selection(.oldestFitting(bytes: 1000)), limit: 1000)
        #expect(report.copied == 4 && report.remaining == 1 && report.stop == .reachedLimit)
    }

    @Test func aStoppedCheckKeepsWhatItProved() async throws {
        let b = try Bench()
        for i in 1...6 { b.library.add("p\(i)", "2020-01-0\(i)", name: "P\(i).HEIC", burst: i > 4 ? "burst" : nil) }
        let drive = try b.open()
        try await b.backUp(drive)
        let stop = StopSignal(), seen = Locked(0)
        b.library.onChunk = { if seen.with({ $0 += 1; return $0 }) == 4 { stop.stop() } }
        let review = try await b.engine(drive).reviewDeletion(stop: stop)
        #expect(review.notChecked == 3)
        #expect(review.ready.count + review.kept.values.reduce(0, +) == 3)
        #expect(try await b.engine(drive).confirmDeletion(review.ready).count == review.ready.count)
        // A burst is never offered in part.
        let frames = review.ready.filter { $0.summary.burstID != nil }.count
        #expect(frames == 0 || frames == 2)
    }

    @Test func photosHangingEndsTheRun() async throws {
        let b = try Bench()
        for i in 10...30 {
            b.library.add("p\(i)", "2020-01-\(i)")
            b.library["p\(i)"]!.error = .stalled
        }
        let report = try await b.backUp()
        #expect(report.stop == .photosNotResponding && report.failures.count == 10 && report.remaining == 12)
    }

    @Test func photosHangingEndsTheCheck() async throws {
        let b = try Bench()
        for i in 10...30 { b.library.add("p\(i)", "2020-01-\(i)", name: "P\(i).HEIC") }
        b.library.add("f", "2020-01-31", name: "F.HEIC", favorite: true)
        let drive = try b.open()
        try await b.backUp(drive)
        for i in 10...30 { b.library["p\(i)"]!.error = .stalled }
        let review = try await b.engine(drive).reviewDeletion()
        #expect(review.photosNotResponding && review.ready.isEmpty && review.kept[.unreadable] == 10)
        #expect(review.notChecked + review.kept.values.reduce(0, +) == 22)
    }

    @Test func iCloudOnlyItemsDoNotTouchTheDrive() async throws {
        let b = try Bench()
        b.library.add("a", "2025-08-20")
        b.library["a"]!.error = .notOnPhone
        let drive = try b.open()
        #expect(try await b.backUp(drive).notOnPhone == ["a"])
        #expect(!FileManager.default.fileExists(atPath: b.root.path + "/.photobackup/unfinished"))
    }

    @Test func folderNamesAreSavedBeforeItIsSafeToUnplug() async throws {
        let b = try Bench()
        b.library.add("a", "2025-08-20")
        let drive = try b.open()
        try await b.backUp(drive)
        #expect(b.volume.savedFolders == ["2025/08", "2025", ""])
        b.volume.savedFolders = []
        _ = try await b.engine(drive).reviewDeletion()
        #expect(b.volume.savedFolders == ["2025/08", "2025", ""])
    }

    @Test func progressKeepsMovingWhenTheSizeWasGuessedFarTooLow() {
        let seen = Locked<[Double]>([])
        let meter = Meter(phase: .copying, sizes: [100_000, 100_000_000], interval: 0) { p in seen.with { $0.append(p.fraction) } }
        meter.begin(0)
        for _ in 0..<200 { meter.moved(20_000) }
        let values = seen.with { $0 }
        #expect(zip(values, values.dropFirst()).allSatisfy { $0 < $1 })
        #expect(values.last! < 0.001)
    }

    @Test func lookingAgainDoesNotAskPhotosForTheSameFiles() async throws {
        let b = try Bench()
        for i in 1...5 { b.library.add("p\(i)", "2020-01-0\(i)") }
        let cache = ListingCache(), drive = try b.open()
        let engine = { BackupEngine(source: b.library, drive: drive, timeZone: utc.timeZone, listings: cache) }
        let first = try await engine().plan()
        let asked = b.library.listings.with { $0 }
        b.library["p1"]!.summary.modificationDate = day("2024-01-01")
        let second = try await engine().plan()
        #expect(b.library.listings.with { $0 } == asked + 1)
        #expect(first.newBytes == second.newBytes)
    }

    // MARK: Finding the folder

    private func folder(_ root: URL, _ path: String) throws -> URL {
        let url = root.appendingPathComponent(path, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test(arguments: ["2025", "2025/08", "Unknown date"])
    func pickingInsideTheBackupIsRefused(_ inside: String) throws {
        let b = try Bench()
        let url = try folder(b.root, "Photo Backup/" + inside)
        #expect(throws: BackupFolder.LocateError.insideBackup) { try BackupFolder.locate(in: url) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: url.path).isEmpty)
    }

    @Test func anUnrelatedFolderInsideIsAllowed() throws {
        let b = try Bench()
        let url = try folder(b.root, "Photo Backup/My stuff")
        #expect(try BackupFolder.locate(in: url).lastPathComponent == "Photo Backup")
    }

    @Test func aHandMadeArchiveIsLeftAlone() throws {
        let b = try Bench()
        _ = try folder(b.root, "Photo Backup/2019/Wedding")
        #expect(try BackupFolder.locate(in: b.root).lastPathComponent == "Photo Backup 2")
    }

    @Test func aStrayFileDoesNotHideAGenuineBackup() throws {
        let b = try Bench()
        _ = try folder(b.root, "Photo Backup/2019/07")
        try b.put("Photo Backup/2019/note.txt", Data("x".utf8))
        #expect(try BackupFolder.locate(in: b.root).lastPathComponent == "Photo Backup")
    }

    @Test func aRenamedBackupIsFound() throws {
        let b = try Bench()
        let made = try BackupFolder.locate(in: b.root)
        _ = try BackupDrive(volume: DiskVolume(root: made))
        let renamed = b.root.appendingPathComponent("iPhone Photos", isDirectory: true)
        try FileManager.default.moveItem(at: made, to: renamed)
        #expect(try BackupFolder.locate(in: b.root).lastPathComponent == "iPhone Photos")
    }

    @Test func forbiddenSignsInsideEmojiAreReplaced() {
        for name in ["Top *\u{FE0F}\u{20E3} pick.jpg", "a?\u{FE0F}.jpg", "a/\u{0338}b.jpg"] {
            let clean = FileNaming.sanitize(name)
            #expect(!clean.unicodeScalars.contains { "*?/".unicodeScalars.contains($0) }, "\(clean)")
        }
    }
}
