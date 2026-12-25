import Foundation
import Testing
@testable import BackupCore

@Suite struct BackupTests {
    @Test func sortsIntoYearAndMonth() async throws {
        let b = try Bench()
        b.library.add("a", "2025-08-20", name: "IMG_1.HEIC")
        b.library.add("b", "2024-12-31", name: "IMG_2.JPG")
        b.library.add("c", nil, name: "old.png")
        let report = try await b.backUp()
        #expect(report.copied == 3 && report.stop == nil && report.failures.isEmpty)
        #expect(Set(b.files().keys) == ["2025/08/IMG_1.HEIC", "2024/12/IMG_2.JPG", "Unknown date/old.png"])
        #expect(b.leftovers().isEmpty)
        let date = try FileManager.default.attributesOfItem(atPath: b.root.path + "/2025/08/IMG_1.HEIC")[.modificationDate] as? Date
        #expect(date == day("2025-08-20"))
    }

    @Test func secondRunCopiesAndReadsNothing() async throws {
        let b = try Bench()
        b.library.add("a", "2025-08-20"); b.library.add("b", "2025-08-21", name: "x.JPG")
        try await b.backUp()
        b.library.streams.with { $0 = 0 }
        let plan = try await b.engine(b.open()).plan()
        #expect(plan.new.isEmpty && plan.alreadyBackedUp.count == 2)
        #expect(b.library.streams.with { $0 } == 0)
    }

    @Test func recognisesFilesByContentWhenTheListIsLost() async throws {
        let b = try Bench()
        b.library.add("a", "2025-08-20"); b.library.add("b", "2025-08-21")  // same name, same month
        try await b.backUp()
        let before = b.files()
        #expect(before.count == 2)
        try FileManager.default.removeItem(at: b.root.appendingPathComponent(PrivateFolder.name))
        // The phone was also restored, so every identifier changed.
        for id in ["a", "b"] {
            var entry = b.library[id]!; b.library.remove(id)
            entry.summary.id = "new-" + id; b.library["new-" + id] = entry
        }
        let report = try await b.backUp()
        #expect(report.recognized == 2 && report.copied == 0)
        #expect(b.files() == before)
        let review = try await b.engine(b.open()).reviewDeletion()
        #expect(review.ready.count == 2)
    }

    @Test func recognisesAcrossTimeZoneMonthBoundary() async throws {
        let b = try Bench()
        b.library.add("a", "2025-08-31 23:30")
        try await b.backUp()
        try FileManager.default.removeItem(at: b.root.appendingPathComponent(PrivateFolder.name))
        let engine = b.engine(try b.open(), timeZone: TimeZone(secondsFromGMT: 9 * 3600)!)
        let report = await engine.run(try await engine.plan().new)
        #expect(report.recognized == 1 && b.files().count == 1)
    }

    @Test func sameNameDifferentPhotoKeepsBoth() async throws {
        let b = try Bench()
        let live = FakeLibrary.File(type: 9, role: .original, name: "IMG_0001.MOV", data: Data("movie".utf8))
        b.library.add("a", "2025-08-01"); b.library.add("b", "2025-08-02", extra: [live])
        try await b.backUp()
        #expect(Set(b.files().keys) == ["2025/08/IMG_0001.HEIC", "2025/08/IMG_0001 (2).HEIC", "2025/08/IMG_0001 (2).MOV"])
    }

    @Test func neverTouchesForeignFiles() async throws {
        let b = try Bench()
        let mine = ["2025/08/IMG_0001.HEIC": Data("someone else's".utf8), "2025/08/img_0002.heic": Data("lowercase".utf8),
                    "Taxes/2024.pdf": Data("tax".utf8), "2025/notes.txt": Data("n".utf8),
                    ".photobackup/unfinished/keep.txt": Data("k".utf8)]
        for (path, data) in mine { try b.put(path, data) }
        b.library.add("a", "2025-08-20"); b.library.add("b", "2025-08-21", name: "IMG_0002.HEIC")
        let report = try await b.backUp()
        #expect(report.copied == 2)
        for (path, data) in mine { #expect(b.get(path) == data, "\(path)") }
        #expect(b.get("2025/08/IMG_0001 (2).HEIC") == Data("contents of a".utf8))
        #expect(b.get("2025/08/IMG_0002 (2).HEIC") == Data("contents of b".utf8))
    }

    @Test func fileInTheWayOfAFolderIsReportedNotReplaced() async throws {
        let b = try Bench()
        try b.put("2025", Data("a file".utf8))
        b.library.add("a", "2025-08-20"); b.library.add("b", "2024-08-20")
        let report = try await b.backUp()
        #expect(report.failures.count == 1 && report.copied == 1 && report.stop == nil)
        #expect(b.get("2025") == Data("a file".utf8))
    }

    @Test func doesNotFollowLinksOutOfTheFolder() async throws {
        let b = try Bench()
        let outside = b.root.deletingLastPathComponent().appendingPathComponent("outside-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createSymbolicLink(at: b.root.appendingPathComponent("2025"), withDestinationURL: outside)
        b.library.add("a", "2025-08-20")
        #expect(try await b.backUp().failures.count == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
    }

    @Test func copiesEveryPartOfAnEditedLivePhoto() async throws {
        let b = try Bench()
        let f = { (t: Int, r: ResourceRole, n: String) in FakeLibrary.File(type: t, role: r, name: n, data: Data("\(t)".utf8)) }
        b.library.add("a", "2025-08-20", extra: [f(9, .original, "IMG_0001.MOV"), f(5, .edited, "FullSizeRender.heic"),
            f(10, .edited, "FullSizeRender.mov"), f(7, .editData, "Adjustments.plist"), f(77, .unrecognized, "future.bin")])
        try await b.backUp()
        #expect(Set(b.files().keys) == Set(["IMG_0001.HEIC", "IMG_0001.MOV", "IMG_0001_edited.heic", "IMG_0001_edited.mov",
            "IMG_0001_editdata.plist", "IMG_0001_extra.bin"].map { "2025/08/" + $0 }))
    }

    @Test func editAfterBackupAddsNewVersionAndKeepsOld() async throws {
        let b = try Bench()
        b.library.add("a", "2025-08-20")
        try await b.backUp()
        for version in 1...2 {
            var e = b.library["a"]!
            e.summary.adjustmentDate = day("2025-09-0\(version)"); e.summary.modificationDate = e.summary.adjustmentDate
            e.files = [e.files[0], .init(type: 5, role: .edited, name: "FullSizeRender.heic", data: Data("edit \(version)".utf8))]
            b.library["a"] = e
            #expect(try await b.engine(b.open()).reviewDeletion().kept == [.changedSinceBackup: 1])
            #expect(try await b.backUp().copied == 1)
        }
        #expect(b.get("2025/08/IMG_0001_edited.heic") == Data("edit 1".utf8))
        #expect(b.get("2025/08/IMG_0001_edited (2).heic") == Data("edit 2".utf8))
        #expect(b.files().count == 3)
        #expect(try await b.engine(b.open()).reviewDeletion().ready.count == 1)
    }

    @Test func laterPartsKeepTheNumberOfTheirPhoto() async throws {
        let b = try Bench(); b.library.add("a", "2025-08-01"); b.library.add("b", "2025-08-02"); try await b.backUp()
        b.library["b"]!.files.append(.init(type: 5, role: .edited, name: "FullSizeRender.heic", data: Data("e".utf8)))
        b.library["b"]!.summary.adjustmentDate = day("2025-09-01")
        try await b.backUp()
        #expect(b.get("2025/08/IMG_0001_edited (2).heic") == Data("e".utf8))
    }

    @Test func itemsWithMissingPartsAreReportedOnceAndRetriedWhenRepaired() async throws {
        let b = try Bench(); b.library.add("a", "2025-08-01"); b.library["a"]!.problem = "video missing"
        let report = try await b.backUp()
        #expect(report.copied == 1 && report.incomplete == 1)
        let plan = try await b.engine(b.open()).plan()
        #expect(plan.new.isEmpty && plan.incomplete.count == 1 && plan.alreadyBackedUp.isEmpty)
        b.library["a"]!.problem = nil
        b.library["a"]!.files.append(.init(type: 9, role: .original, name: "IMG_0001.MOV", data: Data("m".utf8)))
        #expect(try await b.backUp().copied == 1)
        #expect(try await b.engine(b.open()).plan().alreadyBackedUp.count == 1)
    }

    @Test func errorsNeverCarryNamesFromTheDrive() async throws {
        let b = try Bench(); try b.put("2025", Data())
        b.library.add("a", "2025-08-20", name: "Secret.jpg")
        let report = try await b.backUp()
        #expect(report.failures.count == 1)
        #expect(!report.failures[0].reason.contains("Secret") && !report.failures[0].reason.contains("2025"))
    }

    @Test func largeMonthsStayFast() async throws {
        let b = try Bench()
        for i in 0..<3000 { b.library.add("\(i)", "2025-08-01", name: "IMG_\(i).HEIC") }
        let started = ContinuousClock.now
        let report = try await b.backUp()
        let time = ContinuousClock.now - started
        #expect(report.copied == 3000)
        print("3000 items: \(time)")
        #expect(time < .seconds(30))
    }

    @Test func fileRemovedFromDriveIsCopiedAgain() async throws {
        let b = try Bench()
        b.library.add("a", "2025-08-20"); try await b.backUp()
        try FileManager.default.removeItem(at: b.root.appendingPathComponent("2025/08/IMG_0001.HEIC"))
        #expect(try await b.engine(b.open()).reviewDeletion().kept == [.missingFromDrive: 1])
        #expect(try await b.backUp().copied == 1)
        #expect(try await b.engine(b.open()).reviewDeletion().ready.count == 1)
    }

    @Test func iCloudOnlyItemsAreCountedAndSkipped() async throws {
        let b = try Bench()
        b.library.add("a", "2025-08-20"); b.library.add("b", "2025-08-21", name: "b.jpg")
        b.library["a"]!.error = .notOnPhone
        let report = try await b.backUp()
        #expect(report.notOnPhone == ["a"] && report.copied == 1 && report.failures.isEmpty)
        #expect(try await b.engine(b.open()).reviewDeletion().kept == [.notBackedUp: 1])
    }

    @Test func locatesItsOwnFolder() throws {
        let b = try Bench()
        #expect(try BackupFolder.locate(in: b.root).lastPathComponent == "Photo Backup")
        try b.put("Photo Backup/my old stuff.zip", Data("z".utf8))
        let second = try BackupFolder.locate(in: b.root)
        #expect(second.lastPathComponent == "Photo Backup 2")
        _ = try BackupDrive(volume: DiskVolume(root: second))
        #expect(try BackupFolder.locate(in: b.root).path == second.path)
        #expect(try BackupFolder.locate(in: second).path == second.path)
        // The first folder disappears: the existing backup must still win over making a new one.
        try FileManager.default.removeItem(at: b.root.appendingPathComponent("Photo Backup"))
        #expect(try BackupFolder.locate(in: b.root).path == second.path)
        // The hidden folder is lost and the user picks the backup folder itself.
        try FileManager.default.removeItem(at: second.appendingPathComponent(PrivateFolder.name))
        try b.put("Photo Backup 2/2025/08/a.jpg", Data("a".utf8))
        #expect(try BackupFolder.locate(in: second).path == second.path)
        // Somebody's own archive by year is not ours to use.
        try b.put("Archive/2020/a.jpg", Data("a".utf8))
        #expect(try BackupFolder.locate(in: b.root.appendingPathComponent("Archive")).lastPathComponent == "Photo Backup")
    }
}

@Suite struct NamingTests {
    @Test func makesNamesSafeForEveryDrive() {
        #expect(FileNaming.sanitize("a/b:c?.jpg") == "a_b_c_.jpg")
        #expect(FileNaming.sanitize("..") == "Untitled")
        #expect(FileNaming.sanitize("CON.jpg") == "_CON.jpg")
        #expect(FileNaming.sanitize("name. ") == "name")
        #expect(FileNaming.sanitize(String(repeating: "å", count: 300) + ".heic").utf8.count < 230)
        #expect(FileNaming.number(of: "img_1 (12).heic", for: "IMG_1.HEIC") == 12)
        #expect(FileNaming.number(of: "IMG_1.HEIC", for: "IMG_1.HEIC") == 1)
        #expect(FileNaming.number(of: "a (2).jpg", for: "a (2).jpg") == 1)
        #expect(FileNaming.number(of: "IMG_1 (x).HEIC", for: "IMG_1.HEIC") == nil)
        #expect(FileNaming.number(of: "IMG_10.HEIC", for: "IMG_1.HEIC") == nil)
    }

    @Test(.timeLimit(.minutes(1))) func veryLongNamesStillWork() {
        let long = String(repeating: "写", count: 60) + ".jpg"
        let make = { (t: Int, r: ResourceRole) in SourceResource(index: 0, typeCode: t, role: r, filename: long) }
        let names = FileNaming.names(for: [make(1, .original), make(5, .edited), make(6, .edited), make(7, .editData)])
        #expect(Set(names).count == 4 && names.allSatisfy { $0.utf8.count < 200 && $0.hasSuffix(".jpg") })
    }

    @Test func rejectsPathsThatEscape() {
        for bad in ["", "/etc", "../x", "a/../b", "a//b", "a/.", "a/"] { #expect(DrivePath(bad) == nil, "\(bad)") }
        #expect(DrivePath("2025/08/a.jpg")?.folder == "2025/08")
    }

    @Test func sameTypeAndNameStillGetsDistinctNames() {
        let r = SourceResource(index: 0, typeCode: 1, role: .original, filename: nil, fallbackExtension: "jpg")
        #expect(Set(FileNaming.names(for: [r, r, r])).count == 3)
    }
}
