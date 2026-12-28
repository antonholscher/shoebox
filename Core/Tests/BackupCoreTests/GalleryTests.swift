import Foundation
import Testing
@testable import BackupCore

@Suite struct GalleryTests {
    private func file(_ type: Int, _ name: String, _ role: ResourceRole = .original) -> FakeLibrary.File {
        .init(type: type, role: role, name: name, data: Data("\(name) \(type)".utf8))
    }

    @Test func groupsByYearAndMonthNewestFirst() async throws {
        let b = try Bench()
        b.library.add("a", "2023-07-14"); b.library.add("b", "2025-08-20", favorite: true)
        b.library.add("c", "2025-01-02"); b.library.add("d", "2025-08-01"); b.library.add("e", nil)
        try await b.backUp()
        let gallery = Gallery(try b.open().records)
        #expect(gallery.count == 5)
        #expect(gallery.years.map(\.year) == [2025, 2023, 0])
        #expect(gallery.years[0].months.map(\.month.month) == [8, 1])
        #expect(gallery.years[0].months[0].items.map(\.assets) == [["d"], ["b"]])
        #expect(gallery.years[0].count == 3 && gallery.years[0].cover?.assets == ["b"])
        #expect(gallery.favorites.flatMap(\.items).map(\.assets) == [["b"]])
    }

    @Test func showsTheEditedVersionAndItsOwnMovie() async throws {
        let b = try Bench()
        b.library.add("live", "2025-08-01", name: "L.HEIC", extra: [file(9, "L.MOV")])
        b.library.add("edited", "2025-08-02", name: "E.HEIC", extra: [
            file(9, "E.MOV"), file(5, "FullSizeRender.heic", .edited), file(10, "FullSizeRender.mov", .edited),
            file(7, "Adjustments.plist", .editData)])
        b.library.add("still", "2025-08-03", name: "S.HEIC", extra: [file(9, "S.MOV"), file(5, "x.heic", .edited)])
        b.library.add("video", "2025-08-04")
        b.library["video"]!.files = [file(2, "V.MOV"), file(6, "x.mov", .edited)]
        try await b.backUp()
        let items = Gallery(try b.open().records).years[0].months[0].items
        #expect(items.map(\.file.path.name) == ["L.HEIC", "E_edited.heic", "S_edited.heic", "V_edited.mov"])
        #expect(items.map { $0.motion?.path.name } == ["L.MOV", "E_edited.mov", nil, nil])
        #expect(items.map(\.isVideo) == [false, false, false, true])
        #expect(items[1].files.count == 5)
    }

    @Test func aRestoredPhoneDoesNotDoubleThePhotos() async throws {
        let b = try Bench()
        b.library.add("a", "2025-08-01")
        try await b.backUp()
        var entry = b.library["a"]!; b.library.remove("a")
        entry.summary.id = "new"; b.library["new"] = entry
        try await b.backUp()
        let drive = try b.open()
        #expect(drive.recordCount == 2 && drive.itemCount == 1)
        let gallery = Gallery(drive.records)
        #expect(gallery.count == 1 && gallery.years[0].months[0].items[0].assets == ["a", "new"])
    }

    @Test func remembersThisDayInEarlierYears() async throws {
        let b = try Bench()
        for (id, date) in ["same": "2023-12-28", "sameLater": "2023-12-28 18:00", "today": "2026-12-28", "near": "2024-12-30",
                           "overNewYear": "2025-01-01", "far": "2022-06-01", "old": "2009-12-28 00:00"] { b.library.add(id, date) }
        b.library.add("none", nil)
        try await b.backUp()
        let gallery = Gallery(try b.open().records)
        let exact = gallery.memories(on: day("2026-12-28"), calendar: utc)
        #expect(exact.map(\.yearsAgo) == [3, 17])
        #expect(exact[0].items.map(\.assets) == [["same"], ["sameLater"]])
        // The first days of 2025 are close to 28 December 2024, two years ago.
        let around = gallery.memories(on: day("2026-12-28"), within: 4, calendar: utc)
        #expect(around.map(\.yearsAgo) == [2, 3, 17])
        #expect(around[0].items.map(\.assets) == [["near"], ["overNewYear"]])
        // Four days ago is not a memory yet, although the year has changed.
        #expect(gallery.memories(on: day("2027-01-01"), within: 4, calendar: utc).first?.yearsAgo == 2)
        #expect(gallery.memories(on: day("2028-02-29"), calendar: utc).isEmpty)
    }

    @Test func copyOutChecksTheFile() async throws {
        let b = try Bench()
        b.library.add("a", "2025-08-01", data: Data(repeating: 7, count: 3_000_000))
        try await b.backUp()
        let before = b.files(), drive = try b.open(), record = drive.records[0].files[0]
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("out-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try drive.copyOut(record, to: folder.appendingPathComponent("1"))
        #expect(try Data(contentsOf: folder.appendingPathComponent("1")) == Data(repeating: 7, count: 3_000_000))
        #expect(b.files() == before)
        // An existing file is never overwritten.
        #expect(throws: (any Error).self) { try drive.copyOut(record, to: folder.appendingPathComponent("1")) }
        var bad = Data(repeating: 7, count: 3_000_000); bad[2_999_999] = 8
        try b.put(record.path.text, bad)
        #expect(throws: BackupDrive.CopyOutError.damaged) { try drive.copyOut(record, to: folder.appendingPathComponent("2")) }
        try FileManager.default.removeItem(at: b.root.appendingPathComponent(record.path.text))
        #expect(throws: (any Error).self) { try drive.copyOut(record, to: folder.appendingPathComponent("3")) }
    }
}
