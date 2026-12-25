// Random libraries, edits, faults and damage. Whatever happens: files the app did not make stay as they
// were, nothing is offered for removal without identical bytes on the drive, and backups settle.
import Foundation
import Testing
@testable import BackupCore

struct RNG { var s: UInt64
  mutating func next() -> UInt64 { s &+= 0x9E3779B97F4A7C15; var z = s; z = (z ^ (z>>30)) &* 0xBF58476D1CE4E5B9; z = (z ^ (z>>27)) &* 0x94D049BB133111EB; return z ^ (z>>31) }
  mutating func n(_ k: Int) -> Int { Int(next() % UInt64(k)) }
  mutating func p(_ pct: Int) -> Bool { n(100) < pct } }

@Suite struct Fuzz {
  static let names = ["IMG_0001.HEIC","img_0001.heic","IMG_0002.JPG","IMG_0001 (2).HEIC","IMG_0001_edited.HEIC"]
  static func data(_ r: inout RNG) -> Data { r.p(5) ? Data([7]) : Data((0..<(r.p(20) ? 2500 : 4 + r.n(3))).map { _ in UInt8(r.n(3)) }) }

  @Test(arguments: 0..<8) func fuzz(chunk: Int) async throws {
    for seed in (chunk*100)..<(chunk*100+100) { try await one(seed) }
  }
  func one(_ seed: Int) async throws {
    var r = RNG(s: UInt64(seed)); let b = try Bench(); var foreign: [String: Data] = [:]; var clock = 0; var nextID = 0
    let dates = ["2025-08-31 23:30","2025-08-20","2025-09-01 00:30",nil]
    for (i, p) in ["2025/08/IMG_0001.HEIC","2025/08/IMG_0002.JPG","2025/09/IMG_0001 (2).HEIC","notes.txt","2025/08/IMG_0001_edited.HEIC","Unknown date/IMG_0001.MOV"].enumerated() where r.p(35) {
      let d = i == 3 ? Data("x".utf8) : Self.data(&r); foreign[p] = d; try b.put(p, d) }
    func bump(_ e: inout FakeLibrary.Entry) { clock += 1; e.summary.modificationDate = day("2026-01-01").addingTimeInterval(Double(clock)) }
    var ids: [String] = []
    var known = b.files()
    func checkFiles(_ what: String) {
      let now = b.files()
      for (p, d) in foreign { #expect(now[p] == d, "foreign \(p) seed \(seed) \(what)") }
      for (p, d) in known { #expect(now[p] == d, "changed \(p) seed \(seed) \(what)") }
      known = now
    }
    func safe(_ items: [DeletionReview.Item], _ drive: BackupDrive, _ what: String) {
      let now = b.files(); let all = Set(now.values)
      for i in items { let e = b.library[i.summary.id]!; let rec = drive.record(for: i.summary.id)!
        #expect(!e.summary.isFavorite && e.problem == nil && e.files.allSatisfy { !$0.raw }, "seed \(seed) \(what)")
        #expect(rec.files.count == e.files.count)
        for f in e.files { #expect(all.contains(f.data), "seed \(seed) not on drive \(what)")
          #expect(rec.files.contains { $0.typeCode == f.type && now[$0.path.text] == f.data }, "seed \(seed) record \(what)") } }
    }
    for _ in 0..<(6 + r.n(10)) {
      // library changes
      for _ in 0..<r.n(4) {
        let what = r.n(10)
        if what < 4 || ids.isEmpty {
          nextID += 1; let id = "a\(nextID)"; ids.append(id)
          var extra: [FakeLibrary.File] = []
          if r.p(30) { extra.append(.init(type: 9, role: .original, name: "IMG_0001.MOV", data: Self.data(&r))) }
          b.library.add(id, dates[r.n(4)], name: Self.names[r.n(5)], data: Self.data(&r), favorite: r.p(15), burst: r.p(15) ? "B" : nil, extra: extra, raw: r.p(5))
        } else { let id = ids[r.n(ids.count)]; var e = b.library[id]!
          switch what {
          case 4,5: e.files.removeAll { $0.type == 5 }; e.files.append(.init(type: 5, role: .edited, name: "x.HEIC", data: Self.data(&r))); bump(&e); e.summary.adjustmentDate = e.summary.modificationDate
          case 6: e.files.removeAll { $0.type == 5 }; bump(&e); e.summary.adjustmentDate = nil
          case 7: e.summary.isFavorite.toggle(); if r.p(70) { bump(&e) }
          case 8: e.files[0].data = Self.data(&r); bump(&e)
          default: if r.p(50) { e.problem = e.problem == nil ? "missing" : nil } else { _ = 0 }; bump(&e) }
          b.library[id] = e }
      }
      // drive changes
      if r.p(50) { let mine = b.files().keys.filter { foreign[$0] == nil }.sorted()
        if !mine.isEmpty { let p = mine[r.n(mine.count)]; var d = b.get(p)!
          switch r.n(4) {
          case 0,1: if !d.isEmpty { d[d.count-1] ^= 1; try b.put(p, d) }
          case 2: try FileManager.default.removeItem(at: b.root.appendingPathComponent(p))
          default: let to = (p as NSString).deletingLastPathComponent + "/IMG_0001 (\(3+r.n(3))).HEIC"
            if b.get(to) == nil { try FileManager.default.moveItem(at: b.root.appendingPathComponent(p), to: b.root.appendingPathComponent(to)) } } }
        known = b.files() }
      if r.p(12) { try? FileManager.default.removeItem(at: r.p(50) ? b.manifest() : b.root.appendingPathComponent(".photobackup")) }
      let drive = try b.open(); let tz = r.p(20) ? TimeZone(secondsFromGMT: 7200)! : utc.timeZone
      let e = b.engine(drive, timeZone: tz)
      func fault() { if r.p(40) { b.volume.stepsUntilFailure = r.n(25); b.volume.tearManifest = r.p(50)
          b.volume.failure = [.disconnected,.full,.io(code: 5, action: "x")][r.n(3)]; b.volume.failsOnce = r.p(50) } }
      if r.p(70) { let plan = try await e.plan(); fault()
        _ = await e.run(plan.selection(.oldestFitting(bytes: 1)), limit: r.p(20) ? Int64(r.n(3000)) : .max); checkFiles("run") }
      if r.p(60), !b.volume.dead { if r.p(50) { b.volume.stepsUntilFailure = nil }; if r.p(30) { fault() }
        if let v = try? await e.reviewDeletion() { safe(v.ready, drive, "review")
          if let id = ids.isEmpty ? nil : ids[r.n(ids.count)], r.p(20), var x = b.library[id] { x.files[0].data = Data("late".utf8); bump(&x); b.library[id] = x }
          if let mineP = b.files().keys.filter({ foreign[$0] == nil }).sorted().first, r.p(20), var d = b.get(mineP), !d.isEmpty { d[0] ^= 1; try b.put(mineP, d); known = b.files() }
          let ok = (try? await e.confirmDeletion(v.ready)) ?? []; safe(ok, drive, "confirm")
          if r.p(30) { for i in ok { b.library.remove(i.summary.id); ids.removeAll { $0 == i.summary.id } } } }
        checkFiles("review") }
    }
    // settle
    func full() async throws -> (BackupReport, DeletionReview) { let d = try b.open(); let e = b.engine(d)
      let rep = await e.run(try await e.plan().new); #expect(rep.failures.isEmpty && rep.stop == nil, "seed \(seed) \(rep)")
      let p2 = try await e.plan(); #expect(p2.new.isEmpty, "seed \(seed) unsettled \(p2.new)")
      return (rep, try await e.reviewDeletion()) }
    _ = try await full(); let (_, v) = try await full(); checkFiles("settle")
    let n = b.files().count; let (r3, v3) = try await full(); #expect(r3.copied + r3.recognized == 0 && b.files().count == n, "seed \(seed) \(r3) \(v.kept) \(v3.kept)")
    for bad in [KeepReason.changedSinceBackup, .damagedOnDrive, .missingFromDrive, .notBackedUp] { #expect(v.kept[bad] == nil, "seed \(seed) \(v.kept)") }
    safe(v3.ready, try b.open(), "end")
    // lost list
    let known2 = b.files()
    try? FileManager.default.removeItem(at: b.manifest()); let (r4, _) = try await full()
    // Files already there are recognised by name, month and contents, not saved twice. (A file the
    // user gave another name is not recognised; an extra copy is the safe outcome.)
    func family(_ p: String) -> String { p.lowercased().replacingOccurrences(of: #" \(\d+\)(?=\.)"#, with: "", options: .regularExpression) }
    for (p, d) in b.files() where known2[p] == nil {
      #expect(!known2.contains { $0.value == d && family($0.key) == family(p) }, "seed \(seed) \(p) \(r4.copied)")
    }
  }
}
