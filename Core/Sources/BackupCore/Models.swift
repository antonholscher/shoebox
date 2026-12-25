import Foundation

/// The folder a photo belongs in: a year and month, or "Unknown date".
public struct CaptureMonth: Hashable, Comparable, Codable, Sendable {
    /// 0 means the capture date is unknown.
    public let year: Int
    public let month: Int

    public static let unknown = CaptureMonth(year: 0, month: 0)

    public init(year: Int, month: Int) {
        self.year = year
        self.month = month
    }

    public init(date: Date?, calendar: Calendar) {
        guard let date else { self = .unknown; return }
        let parts = calendar.dateComponents([.year, .month], from: date)
        guard let year = parts.year, let month = parts.month, (1...9999).contains(year) else {
            self = .unknown
            return
        }
        self.init(year: year, month: month)
    }

    public var isUnknown: Bool { year == 0 }

    public var folder: String {
        isUnknown ? "Unknown date" : Self.pad(year, 4) + "/" + Self.pad(month, 2)
    }

    public static func < (a: CaptureMonth, b: CaptureMonth) -> Bool {
        (a.year, a.month) < (b.year, b.month)
    }

    private static func pad(_ value: Int, _ width: Int) -> String {
        let text = String(value)
        return String(repeating: "0", count: max(0, width - text.count)) + text
    }
}

public enum MediaKind: String, Codable, Sendable {
    case photo, video, other
}

/// What the photo library can say about an item cheaply, without listing its files.
public struct AssetSummary: Hashable, Sendable, Identifiable {
    public var id: String
    public var captureDate: Date?
    /// Moves on any change, including ones that do not alter the picture.
    public var modificationDate: Date?
    /// Moves when the picture is edited.
    public var adjustmentDate: Date?
    public var kind: MediaKind
    public var isFavorite: Bool
    public var burstID: String?
    /// False for items iOS will not let an app delete, such as ones synced from a computer.
    public var canDelete: Bool
    /// Rough size from resolution or duration, used only when the real size is unavailable.
    public var roughBytes: Int64
    public var latitude: Double?
    public var longitude: Double?

    public init(
        id: String, captureDate: Date?, modificationDate: Date? = nil, adjustmentDate: Date? = nil,
        kind: MediaKind = .photo, isFavorite: Bool = false, burstID: String? = nil,
        canDelete: Bool = true, roughBytes: Int64 = 3_000_000,
        latitude: Double? = nil, longitude: Double? = nil
    ) {
        self.id = id
        self.captureDate = captureDate
        self.modificationDate = modificationDate
        self.adjustmentDate = adjustmentDate
        self.kind = kind
        self.isFavorite = isFavorite
        self.burstID = burstID
        self.canDelete = canDelete
        self.roughBytes = roughBytes
        self.latitude = latitude
        self.longitude = longitude
    }
}

public enum ResourceRole: String, Codable, Sendable {
    /// An original: photo, video, RAW companion or Live Photo movie.
    case original
    /// The edited version, as shown in Photos.
    case edited
    /// Data Photos needs to re-open an edit. Kept so nothing is lost.
    case editData
    /// A type this version does not recognise. Copied anyway.
    case unrecognized
}

/// One file belonging to an asset. A Live Photo, for example, has at least two.
public struct SourceResource: Hashable, Sendable {
    /// Position in the asset's file list; identifies the file when streaming.
    public var index: Int
    public var typeCode: Int
    public var role: ResourceRole
    public var filename: String?
    public var fallbackExtension: String?
    public var isRAW: Bool
    public var knownBytes: Int64?

    public init(
        index: Int, typeCode: Int, role: ResourceRole, filename: String?,
        fallbackExtension: String? = nil, isRAW: Bool = false, knownBytes: Int64? = nil
    ) {
        self.index = index
        self.typeCode = typeCode
        self.role = role
        self.filename = filename
        self.fallbackExtension = fallbackExtension
        self.isRAW = isRAW
        self.knownBytes = knownBytes
    }
}

public struct AssetFiles: Hashable, Sendable {
    public var resources: [SourceResource]
    /// Set when files that should be there are missing. Such an asset is copied but never deleted.
    public var problem: String?

    public init(resources: [SourceResource], problem: String? = nil) {
        self.resources = resources
        self.problem = problem
    }

    /// Changes when files are added, removed or replaced by a different kind.
    public var signature: String {
        resources.map { "\($0.typeCode):\($0.filename ?? "")" }.sorted().joined(separator: "|")
    }
}

public enum SourceError: Error, Equatable, Sendable {
    /// The original is only in iCloud. The app never goes online, so it cannot copy it.
    case notOnPhone
    case assetMissing
    /// The library stopped delivering data.
    case stalled
    case unreadable(String)
}

/// The phone's photo library, reduced to what the backup needs.
public protocol PhotoSource: Sendable {
    /// Whether file sizes are known up front. If not, space needs are estimated.
    var reportsSizes: Bool { get }
    func assets() async throws -> [AssetSummary]
    func files(of assetID: String) async throws -> AssetFiles
    /// Delivers the complete original bytes in order. An error thrown by `receive` stops the stream
    /// and is rethrown. Returning normally means every byte was delivered.
    func stream(
        _ resource: SourceResource, of assetID: String,
        receive: @escaping @Sendable (Data) throws -> Void
    ) async throws
}
