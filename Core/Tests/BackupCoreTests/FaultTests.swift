import Foundation
import Testing
@testable import BackupCore

@Suite struct FaultTests {
    @Test func corruptedCopyIsRetried() async throws {
        let b = try Bench(); b.library.add("a", "2025-08-20")
        let drive = try b.open(); b.volume.corruptNextWrite = true
        #expect(try await b.backUp(drive).copied == 1)
        #expect(b.get("2025/08/IMG_0001.HEIC") == Data("contents of a".utf8) && b.leftovers().isEmpty)
    }

    @Test func persistentCorruptionNeverProducesAFile() async throws {
        let b = try Bench()
        for i in 1...9 { b.library.add("\(i)", "2025-08-0\(i)", name: "\(i).jpg") }
        let drive = try b.open(); b.volume.corruptNextWrite = true; b.volume.corruptAlways = true
        let report = try await b.backUp(drive)
        #expect(report.copied == 0 && report.stop == .driveTrouble && report.failures.count == 5)
        #expect(b.files().isEmpty && b.leftovers().isEmpty)
        #expect(try await b.engine(drive).reviewDeletion().ready.isEmpty)
    }

    @Test func fullDriveStopsCleanlyAndResumes() async throws {
        let b = try Bench()
        for i in 1...5 { b.library.add("\(i)", "2025-08-0\(i)", name: "\(i).jpg") }
        let drive = try b.open(); b.volume.stepsUntilFailure = 12; b.volume.failure = .full
        let report = try await b.backUp(drive)
        #expect(report.stop == .driveFull && report.copied + report.remaining == 5 && report.copied > 0)
        #expect(b.leftovers().isEmpty)
        let next = try await b.backUp()
        #expect(next.stop == nil && next.copied + next.recognized == report.remaining && b.files().count == 5)
    }

    @Test func oversizedFileOnFAT32DoesNotStopTheRest() async throws {
        let b = try Bench()
        b.library.add("a", "2025-08-01", name: "a.jpg"); b.library.add("b", "2025-08-02", name: "b.jpg")
        let drive = try b.open()
        b.volume.failure = .fileTooLarge; b.volume.stepsUntilFailure = 1; b.volume.failsOnce = true
        let report = try await b.backUp(drive)
        #expect(report.failures.first?.reason.contains("FAT32") == true && report.failures.count == 1)
        #expect(report.stop == nil && report.copied == 1 && b.leftovers().isEmpty)
    }

    @Test func oversizedFileIsSkippedBeforeCopying() async throws {
        let b = try Bench()
        b.library.add("a", "2025-08-01", name: "a.mov", data: Data(count: 5000)); b.library.add("b", "2025-08-02", name: "b.jpg")
        let drive = try b.open(); b.volume.largestFile = 4000
        let report = try await b.backUp(drive)
        #expect(report.copied == 1 && report.failures.count == 1 && b.library.streams.with { $0 } == 1)
    }

    @Test func stoppingMidFileLeavesNothingBehind() async throws {
        let b = try Bench(); b.library.add("a", "2025-08-20", data: Data(repeating: 7, count: 50_000))
        let stop = StopSignal(); let chunks = Locked(0)
        b.library.onChunk = { if chunks.with({ $0 += 1; return $0 }) == 10 { stop.stop() } }
        let engine = b.engine(try b.open())
        let report = await engine.run(try await engine.plan().new, stop: stop)
        #expect(report.stop == .stoppedByUser && report.remaining == 1 && b.files().isEmpty && b.leftovers().isEmpty)
    }

    /// Pulls the cable at every possible step of a backup, one run per step, then plugs it back in.
    /// Whatever happened, the next run must finish the job without duplicates or damaged files, and
    /// nothing may ever be offered for deletion without an exact copy.
    @Test(arguments: [false, true]) func survivesTheCableBeingPulledAtAnyMoment(tear: Bool) async throws {
        for step in 0..<60 {
            let b = try Bench()
            let foreign = Data("mine".utf8); try b.put("2025/08/IMG_0001.HEIC", foreign)
            let mov = FakeLibrary.File(type: 9, role: .original, name: "IMG_0001.MOV", data: Data(repeating: 3, count: 2500))
            b.library.add("a", "2025-08-01", extra: [mov]); b.library.add("b", "2025-08-02")
            b.library.add("c", "2025-09-02"); b.library.add("d", "2025-08-01")
            let drive = try b.open()
            b.volume.stepsUntilFailure = step; b.volume.tearManifest = tear
            let first = try await b.backUp(drive)
            let finished = b.volume.dead == false
            #expect(finished == (first.stop == nil), "step \(step)")

            for item in try await b.engine(b.open()).reviewDeletion().ready { try expectExactCopy(b, item.summary.id) }
            let second = try await b.backUp()
            #expect(second.stop == nil && second.failures.isEmpty, "step \(step)")
            let review = try await b.engine(b.open()).reviewDeletion()
            #expect(review.ready.count == 4, "step \(step) \(review.kept)")
            for item in review.ready { try expectExactCopy(b, item.summary.id) }
            #expect(b.files().count == 6 && b.get("2025/08/IMG_0001.HEIC") == foreign, "step \(step) \(b.files().keys)")
            #expect(b.leftovers().isEmpty)
        }
    }

    private func expectExactCopy(_ b: Bench, _ id: String) throws {
        let record = try #require(try b.open().record(for: id))
        let entry = try #require(b.library[id])
        #expect(record.files.map { b.get($0.path.text) } == entry.files.map(\.data))
    }

    @Test func hostileListCannotPointOutside() async throws {
        let b = try Bench(); b.library.add("a", "2025-08-20"); try await b.backUp()
        let text = try String(contentsOf: b.manifest(), encoding: .utf8)
        try text.replacingOccurrences(of: "2025/08/IMG", with: "../../IMG").write(to: b.manifest(), atomically: true, encoding: .utf8)
        #expect(try b.open().records.isEmpty)
    }

    @Test func newerFormatIsRefused() throws {
        let b = try Bench()
        try b.put(".photobackup/backup.json", Data(#"{"id":"\#(UUID().uuidString)","format":99,"created":0}"#.utf8))
        #expect(throws: BackupDrive.OpenError.madeByNewerVersion) { try b.open() }
    }
}

@Suite struct PlanTests {
    private func plan(_ sizes: [(String?, Int64)], free: Int64?, estimate: Bool = false) -> BackupPlan {
        BackupPlan(new: sizes.enumerated().map { i, s in
            PlannedAsset(summary: AssetSummary(id: "\(i)", captureDate: s.0.map(day)),
                         month: CaptureMonth(date: s.0.map(day), calendar: utc), bytes: s.1)
        }, alreadyBackedUp: [], incomplete: [], years: [], freeBytes: free, isEstimate: estimate)
    }
    private let gb: Int64 = 1_000_000_000

    @Test func saysUpFrontWhenItWillNotFit() {
        let p = plan([(nil, 5 * gb), ("2023-01-01", 100 * gb), ("2024-01-01", 60 * gb), ("2025-01-01", 50 * gb)], free: 140 * gb)
        guard case .tooLarge(let missing) = p.verdict(for: .everything) else { Issue.record("should not fit"); return }
        #expect(missing == 77 * gb)
        #expect(p.verdict(for: .years([2024, 2025])) == .fits)
        #expect(p.countFitting(bytes: p.fittingBytes) == 2 && p.verdict(for: .oldestFitting(bytes: p.fittingBytes)) == .fits)
        #expect(p.selection(.oldestFitting(bytes: 1)).map(\.month.year) == [2023, 2024, 2025, 0])
    }

    @Test func estimatesNearTheLimitAreFlagged() {
        #expect(plan([("2024-01-01", 100 * gb)], free: 110 * gb, estimate: true).verdict(for: .everything) == .tight)
        #expect(plan([("2024-01-01", 100 * gb)], free: 110 * gb).verdict(for: .everything) == .fits)
        #expect(plan([("2024-01-01", gb)], free: nil).verdict(for: .everything) == .unknown)
        #expect(plan([], free: 0).verdict(for: .everything) == .fits)
    }

    @Test func countsPerYearAndIgnoresWhatIsAlreadyThere() async throws {
        let b = try Bench()
        b.library.add("a", "2024-01-01", data: Data(count: 500)); b.library.add("b", "2025-01-01", data: Data(count: 700))
        #expect(try await b.backUp(scope: .years([2024])).copied == 1)
        let p = try await b.engine(b.open()).plan()
        #expect(p.years == [YearSummary(year: 2025, total: 1, new: 1, newBytes: 700), YearSummary(year: 2024, total: 1, new: 0, newBytes: 0)])
        #expect(p.newBytes == 700 && !p.isEstimate)
        b.library.reportsSizes = false
        #expect(try await b.engine(b.open()).plan().isEstimate)
    }

    @Test func limitedRunSkipsPastICloudItemsAndStopsAtTheLimit() async throws {
        let b = try Bench()
        for i in 1...6 { b.library.add("\(i)", "2025-08-0\(i)", name: "\(i).jpg", data: Data(count: 100)) }
        for i in 1...3 { b.library["\(i)"]!.error = .notOnPhone }
        let engine = b.engine(try b.open())
        let report = await engine.run(try await engine.plan().selection(.oldestFitting(bytes: 250)), limit: 250)
        #expect(report.notOnPhone.count == 3 && report.copied == 2 && report.stop == .reachedLimit && report.remaining == 1)
    }

    @Test func limitCountsWholeBlocks() async throws {
        let b = try Bench()
        for i in 1...9 { b.library.add("\(i)", "2025-08-0\(i)", name: "\(i).jpg") }
        let drive = try b.open(); b.volume.blockBytes = 131_072
        let engine = b.engine(drive), limit: Int64 = 131_072 * 5
        let report = await engine.run(try await engine.plan().new, limit: limit)
        #expect(report.copied == 5 && report.stop == .reachedLimit)
    }

    @Test func fileInPlaceOfAYearDoesNotStopOtherYears() async throws {
        let b = try Bench(); try b.put("2020", Data("x".utf8))
        for i in 1...7 { b.library.add("\(i)", "2020-08-0\(i)", name: "\(i).jpg") }
        b.library.add("z", "2025-08-01")
        let report = try await b.backUp()
        #expect(report.failures.count == 7 && report.copied == 1 && report.stop == nil)
    }

    @Test func countsWholeBlocks() async throws {
        let b = try Bench(); b.library.add("a", "2025-01-01", data: Data(count: 10))
        let drive = try b.open(); b.volume.blockBytes = 131_072
        #expect(try await b.engine(drive).plan().newBytes == 131_072)
    }

    @Test func progressAlwaysRisesAndEndsAtOne() async throws {
        let b = try Bench(); b.library.reportsSizes = false
        for i in 1...4 { b.library.add("\(i)", "2025-08-0\(i)", name: "\(i).mov", data: Data(count: 4_000_000)) }
        let engine = BackupEngine(source: b.library, drive: try b.open(), progressInterval: 0); let seen = Locked<[Double]>([])
        _ = await engine.run(try await engine.plan().new) { p in seen.with { $0.append(p.fraction) } }
        let values = seen.with { $0 }
        #expect(values.count > 10 && zip(values, values.dropFirst()).allSatisfy { $0 <= $1 } && values.last == 1)
    }
}

@Suite struct DeletionTests {
    @Test func offersOnlyProvenNonFavorites() async throws {
        let b = try Bench()
        b.library.add("ok", "2025-08-01", name: "1.jpg"); b.library.add("fav", "2025-08-02", name: "2.jpg", favorite: true)
        b.library.add("raw", "2025-08-03", name: "3.dng", raw: true); b.library.add("part", "2025-08-04", name: "4.jpg")
        b.library.add("locked", "2025-08-05", name: "5.jpg")
        b.library["part"]!.problem = "video missing"; b.library["locked"]!.summary.canDelete = false
        #expect(try await b.backUp().copied == 5)
        b.library.add("late", "2025-08-06", name: "6.jpg")
        let review = try await b.engine(b.open()).reviewDeletion()
        #expect(review.ready.map(\.summary.id) == ["ok"])
        #expect(review.kept == [.favorite: 1, .raw: 1, .incomplete: 1, .protectedByPhotos: 1, .notBackedUp: 1])
    }

    @Test func damagedFileOnDriveBlocksDeletion() async throws {
        let b = try Bench(); b.library.add("a", "2025-08-01"); try await b.backUp()
        var data = b.get("2025/08/IMG_0001.HEIC")!; data[0] ^= 1  // same size
        try b.put("2025/08/IMG_0001.HEIC", data)
        #expect(try await b.engine(b.open()).reviewDeletion().kept == [.damagedOnDrive: 1])
    }

    @Test func everyReviewReadsTheDriveAgain() async throws {
        let b = try Bench(); b.library.add("a", "2025-08-01")
        let drive = try b.open(); try await b.backUp(drive); let engine = b.engine(drive)
        for round in 1...2 {
            #expect(try await engine.reviewDeletion().ready.count == 1); #expect(b.volume.fileReads == round)
        }
        // Damaged while the app was looking away, with the same size and the drive still "open".
        var data = b.get("2025/08/IMG_0001.HEIC")!; data[0] ^= 1; try b.put("2025/08/IMG_0001.HEIC", data)
        #expect(try await engine.reviewDeletion().kept == [.damagedOnDrive: 1])
        // The next backup makes a good copy without touching the damaged one.
        #expect(try await engine.plan().new.count == 1)
        #expect(try await b.backUp().copied == 1)
        #expect(b.get("2025/08/IMG_0001.HEIC") == data)
        #expect(b.get("2025/08/IMG_0001 (2).HEIC") == Data("contents of a".utf8))
        #expect(try await b.engine(b.open()).reviewDeletion().ready.count == 1)
    }

    @Test func fileTouchedBetweenReviewAndDeletionIsKept() async throws {
        let b = try Bench(); b.library.add("a", "2025-08-01")
        let drive = try b.open(); try await b.backUp(drive); let engine = b.engine(drive)
        let ready = try await engine.reviewDeletion().ready
        #expect(try await engine.confirmDeletion(ready).count == 1)
        var data = b.get("2025/08/IMG_0001.HEIC")!; data[0] ^= 1; try b.put("2025/08/IMG_0001.HEIC", data)
        #expect(try await engine.confirmDeletion(ready).isEmpty)
    }

    @Test func changedContentsAreBackedUpAfterTheReviewNotices() async throws {
        let b = try Bench(); b.library.add("a", "2025-08-01"); try await b.backUp()
        b.library["a"]!.files[0].data = Data("replaced".utf8); b.library["a"]!.summary.modificationDate = day("2025-10-01")
        #expect(try await b.engine(b.open()).reviewDeletion().kept == [.changedSinceBackup: 1])
        #expect(try await b.backUp().copied == 1)
        #expect(try await b.engine(b.open()).reviewDeletion().ready.count == 1)
    }

    @Test func newPlaceAndDateAreSavedBeforeDeletion() async throws {
        let b = try Bench(); b.library.add("a", "2025-08-01"); try await b.backUp()
        b.library["a"]!.summary.latitude = 59.3; b.library["a"]!.summary.modificationDate = day("2025-10-01")
        #expect(try await b.engine(b.open()).reviewDeletion().ready.count == 1)
        #expect(try b.open().record(for: "a")?.latitude == 59.3)
    }

    @Test func touchedItemsAreComparedByContent() async throws {
        let b = try Bench(); b.library.add("same", "2025-08-01", name: "1.jpg"); b.library.add("diff", "2025-08-02", name: "2.jpg")
        try await b.backUp()
        for id in ["same", "diff"] { b.library[id]!.summary.modificationDate = day("2025-10-01") }
        b.library["diff"]!.files[0].data = Data("something else".utf8)
        let review = try await b.engine(b.open()).reviewDeletion()
        #expect(review.ready.map(\.summary.id) == ["same"] && review.kept == [.changedSinceBackup: 1])
    }

    @Test func fullDriveDoesNotBlockTheReview() async throws {
        let b = try Bench(); b.library.add("a", "2025-08-01", name: "a.jpg"); b.library.add("b", "2025-08-02", name: "b.jpg")
        try await b.backUp()
        b.library["b"]!.summary.modificationDate = day("2026-01-01")
        let drive = try b.open(); b.volume.failure = .full; b.volume.stepsUntilFailure = 0
        let review = try await b.engine(drive).reviewDeletion()
        #expect(review.ready.map(\.summary.id) == ["a"] && review.kept == [.noRoomForDetails: 1])
    }

    @Test func damagedCopiesCountTowardsTheSpaceNeeded() async throws {
        let b = try Bench(); b.library.add("a", "2025-08-01", data: Data(count: 5000)); try await b.backUp()
        try b.put("2025/08/IMG_0001.HEIC", Data(repeating: 1, count: 5000))
        let engine = b.engine(try b.open())
        _ = try await engine.reviewDeletion()
        #expect(try await engine.plan().newBytes == 5000)
    }

    @Test func burstsAreAllOrNothing() async throws {
        let b = try Bench()
        for i in 1...3 { b.library.add("\(i)", "2025-08-01", name: "\(i).jpg", favorite: i == 2, burst: "x") }
        for i in 4...5 { b.library.add("\(i)", "2025-08-01", name: "\(i).jpg", burst: "y") }
        try await b.backUp()
        let review = try await b.engine(b.open()).reviewDeletion()
        #expect(Set(review.ready.map(\.summary.id)) == ["4", "5"] && review.kept == [.favorite: 1, .partOfKeptBurst: 2])
    }

    @Test func lastCheckCatchesLateChanges() async throws {
        let b = try Bench()
        for i in 1...4 { b.library.add("\(i)", "2025-08-01", name: "\(i).jpg") }
        let drive = try b.open(); try await b.backUp(drive); let engine = b.engine(drive)
        let ready = try await engine.reviewDeletion().ready; #expect(ready.count == 4)
        b.library["1"]!.summary.isFavorite = true
        b.library["2"]!.summary.modificationDate = day("2026-01-01")
        try FileManager.default.removeItem(at: b.root.appendingPathComponent("2025/08/3.jpg"))
        #expect(try await engine.confirmDeletion(ready).map(\.summary.id) == ["4"])
        b.volume.dead = true
        await #expect(throws: VolumeError.disconnected) { try await engine.confirmDeletion(ready) }
    }

    @Test func anotherDriveWithoutTheCopiesOffersNothing() async throws {
        let b = try Bench(), other = try Bench()
        b.library.add("a", "2025-08-01"); try await b.backUp()
        let engine = BackupEngine(source: b.library, drive: try other.open(), timeZone: utc.timeZone)
        #expect(try await engine.reviewDeletion().ready.isEmpty)
    }

    @Test func yearFilterLimitsTheReview() async throws {
        let b = try Bench(); b.library.add("a", "2024-08-01"); b.library.add("b", "2025-08-01"); try await b.backUp()
        #expect(try await b.engine(b.open()).reviewDeletion(years: [2024]).ready.map(\.summary.id) == ["a"])
    }
}
