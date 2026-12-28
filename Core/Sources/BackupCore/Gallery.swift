import Foundation

/// One photo or video on the drive, as shown when browsing.
public struct GalleryItem: Hashable, Sendable, Identifiable {
    /// Every library item saved as this file. After a phone is restored, the same photo has a new identifier.
    public var assets: [String]
    public var month: CaptureMonth
    public var date: Date?
    public var isVideo: Bool
    public var isFavorite: Bool
    public var latitude: Double?
    public var longitude: Double?
    /// The file to show: the edited version if there is one.
    public var file: FileRecord
    /// The moving part of a Live Photo.
    public var motion: FileRecord?
    /// Everything that was saved, for putting the item back on the phone.
    public var files: [FileRecord]

    public var id: String { file.path.text }
    public var bytes: Int64 { files.reduce(0) { $0 + $1.bytes } }
}

/// What the drive holds, arranged for looking back. Built from the list on the drive, so it also knows
/// about photos that are no longer on the phone. Only reads.
public struct Gallery: Sendable {
    public struct Section: Sendable, Identifiable {
        public var month: CaptureMonth
        public var items: [GalleryItem]
        public var id: CaptureMonth { month }
    }

    public struct Year: Sendable, Identifiable {
        public var year: Int
        public var months: [Section]
        public var id: Int { year }
        public var count: Int { months.reduce(0) { $0 + $1.items.count } }
        /// A favourite if there is one.
        public var cover: GalleryItem? {
            let all = months.lazy.flatMap(\.items)
            return all.first { $0.isFavorite && !$0.isVideo } ?? all.first { !$0.isVideo } ?? all.first
        }
    }

    public struct Memory: Sendable, Identifiable {
        public var yearsAgo: Int
        public var items: [GalleryItem]
        public var id: Int { yearsAgo }
    }

    /// Newest first; photos without a date come last.
    public let years: [Year]
    public let favorites: [Section]
    public let count: Int

    public init(_ records: [AssetRecord]) {
        var found: [String: (item: GalleryItem, saved: Date)] = [:]
        for record in records {
            guard let item = GalleryItem(record) else { continue }
            guard var known = found[item.id] else { found[item.id] = (item, record.savedAt); continue }
            let assets = known.item.assets + item.assets
            let favorite = known.item.isFavorite || item.isFavorite
            if record.savedAt > known.saved { known = (item, record.savedAt) }
            known.item.assets = assets.sorted()
            known.item.isFavorite = favorite
            found[item.id] = known
        }
        let items = found.values.map(\.item)
        count = items.count
        let sections = Self.sections(items)
        years = Dictionary(grouping: sections, by: \.month.year)
            .map { Year(year: $0.key, months: $0.value.sorted { $0.month > $1.month }) }
            .sorted { $0.year > $1.year }
        favorites = Self.sections(items.filter(\.isFavorite))
    }

    private static func sections(_ items: [GalleryItem]) -> [Section] {
        Dictionary(grouping: items, by: \.month)
            .map { Section(month: $0.key, items: $0.value.sorted(by: isEarlier)) }
            .sorted { $0.month > $1.month }
    }

    private static func isEarlier(_ a: GalleryItem, _ b: GalleryItem) -> Bool {
        let (x, y) = (a.date ?? .distantPast, b.date ?? .distantPast)
        return x == y ? a.id < b.id : x < y
    }

    /// Photos taken around this date in earlier years, most recent year first. `days` is how far from the
    /// date to look; 0 means exactly that day.
    public func memories(on date: Date, within days: Int = 0, calendar: Calendar) -> [Memory] {
        let today = calendar.startOfDay(for: date)
        let dated = years.lazy.filter { $0.year != 0 }.flatMap(\.months).flatMap(\.items)
        guard let first = dated.compactMap(\.date).min() else { return [] }
        let oldest = max(1, (calendar.dateComponents([.year], from: first, to: today).year ?? 0) + 1)
        let ranges = (1...oldest).compactMap { ago -> (Int, Range<Date>)? in
            guard let anniversary = calendar.date(byAdding: .year, value: -ago, to: today),
                  let start = calendar.date(byAdding: .day, value: -days, to: anniversary),
                  let end = calendar.date(byAdding: .day, value: days + 1, to: anniversary) else { return nil }
            return (ago, start..<end)
        }
        var result: [Int: [GalleryItem]] = [:]
        for item in dated {
            guard let taken = item.date, let (ago, _) = ranges.first(where: { $0.1.contains(taken) }) else { continue }
            result[ago, default: []].append(item)
        }
        return result.map { Memory(yearsAgo: $0.key, items: $0.value.sorted(by: Self.isEarlier)) }
            .sorted { $0.yearsAgo < $1.yearsAgo }
    }
}

extension GalleryItem {
    /// Photos' own numbers for the kinds of files.
    private enum Kind {
        static let photo = 1, video = 2, alternatePhoto = 4, editedPhoto = 5, editedVideo = 6
        static let pairedVideo = 9, editedPairedVideo = 10
    }

    init?(_ record: AssetRecord) {
        func file(_ kind: Int) -> FileRecord? { record.files.first { $0.typeCode == kind } }
        let isVideo = file(Kind.video) != nil || file(Kind.editedVideo) != nil
        let edited = file(isVideo ? Kind.editedVideo : Kind.editedPhoto)
        let original = isVideo ? file(Kind.video) : file(Kind.photo) ?? file(Kind.alternatePhoto)
        guard let shown = edited ?? original ?? record.files.first(where: { $0.role == .original }) else { return nil }
        self.init(
            assets: [record.asset], month: record.month, date: record.captureDate, isVideo: isVideo,
            isFavorite: record.isFavorite, latitude: record.latitude, longitude: record.longitude, file: shown,
            // An edited picture without its own movie was turned into a still.
            motion: isVideo ? nil : file(edited == nil ? Kind.pairedVideo : Kind.editedPairedVideo),
            files: record.files)
    }
}

extension BackupDrive {
    public enum CopyOutError: Error, Equatable, Sendable { case damaged }

    /// Copies a file from the drive to a new file on the phone, and checks that it still is what was saved.
    public func copyOut(_ file: FileRecord, to url: URL, stop: StopSignal = StopSignal()) throws {
        try Data().write(to: url, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        var hasher = StreamHasher()
        try volume.read(file.path) { chunk in
            if stop.isStopped { throw CancellationError() }
            hasher.update(chunk)
            try handle.write(contentsOf: chunk)
        }
        guard hasher.digest() == file.digest else { throw CopyOutError.damaged }
    }
}
