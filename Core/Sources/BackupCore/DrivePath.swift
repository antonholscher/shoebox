import Foundation

/// A path inside the backup folder. It cannot be built from anything that would escape the folder,
/// which matters because paths are also read back from the drive.
public struct DrivePath: Hashable, Sendable, Codable, CustomStringConvertible {
    public let text: String

    public init?(_ text: String) {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") })
        else { return nil }
        self.text = text
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let path = DrivePath(text) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "unsafe path")
        }
        self = path
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(text)
    }

    public var name: String { String(text.split(separator: "/").last!) }

    public var folder: String {
        text.split(separator: "/").dropLast().joined(separator: "/")
    }

    public var description: String { text }
}

/// File names that work on exFAT, FAT32, NTFS and APFS, so the drive opens on any computer.
public enum FileNaming {
    public static func split(_ name: String) -> (stem: String, ext: String) {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex, name.index(after: dot) != name.endIndex
        else { return (name, "") }
        return (String(name[..<dot]), String(name[name.index(after: dot)...]))
    }

    public static func join(_ stem: String, _ ext: String) -> String {
        ext.isEmpty ? stem : stem + "." + ext
    }

    public static func sanitize(_ raw: String) -> String {
        let forbidden = Set("<>:\"/\\|?*".unicodeScalars)
        // Scalars, not characters: a keycap emoji is one character that starts with a plain "*".
        var scalars = String.UnicodeScalarView()
        for scalar in raw.precomposedStringWithCanonicalMapping.unicodeScalars {
            scalars.append(forbidden.contains(scalar) || scalar.value < 32 || scalar.value == 127 ? "_" : scalar)
        }
        var name = String(scalars)
        while let last = name.last, last == "." || last == " " { name.removeLast() }
        while let first = name.first, first == "." || first == " " { name.removeFirst() }
        if name.isEmpty { name = "Untitled" }

        var (stem, ext) = split(name)
        let reserved = ["CON", "PRN", "AUX", "NUL"]
            + (1...9).flatMap { ["COM\($0)", "LPT\($0)"] }
        if reserved.contains(stem.uppercased()) { stem = "_" + stem }
        // Leaves room under the 255-unit limit for suffixes such as "_edited (12)".
        while stem.utf8.count > 180 { stem.removeLast() }
        while ext.utf8.count > 20 { ext.removeLast() }
        return join(stem, ext)
    }

    /// Names are compared this way because exFAT and FAT32 ignore case.
    static func key(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.lowercased()
    }

    static func numbered(_ name: String, _ number: Int) -> String {
        guard number > 1 else { return name }
        let (stem, ext) = split(name)
        return join("\(stem) (\(number))", ext)
    }

    /// The key of `name` without a number like " (2)" at the end, and that number.
    static func base(_ name: String) -> (key: String, number: Int)? {
        let (stem, ext) = split(key(name))
        guard stem.hasSuffix(")"), let open = stem.range(of: " (", options: .backwards), open.lowerBound != stem.startIndex,
              let number = Int(stem[open.upperBound...].dropLast()), number > 1
        else { return nil }
        return (join(String(stem[..<open.lowerBound]), ext), number)
    }

    /// The number that was added to `name` to make `candidate`, or nil if they are unrelated.
    static func number(of candidate: String, for name: String) -> Int? {
        if key(candidate) == key(name) { return 1 }
        guard let found = base(candidate), found.key == key(name) else { return nil }
        return found.number
    }

    /// The wanted file name for each file of an asset, sharing one base name so that the parts of a
    /// Live Photo or RAW pair sit next to each other. Names within the result never clash.
    public static func names(for resources: [SourceResource]) -> [String] {
        let mainName = resources.first { $0.role == .original && $0.filename != nil }?.filename
            ?? resources.first { $0.filename != nil }?.filename
            ?? "Untitled"
        // Shortened before suffixes are added, so that a suffix is never cut off again.
        var stem = split(sanitize(mainName)).stem
        while stem.utf8.count > 150 { stem.removeLast() }
        while stem.last == " " || stem.last == "." { stem.removeLast() }

        var used = Set<String>()
        return resources.map { resource in
            var ext = resource.filename.map { split(sanitize($0)).ext } ?? ""
            if ext.isEmpty { ext = resource.fallbackExtension ?? "" }
            let base: String
            switch resource.role {
            case .original: base = stem
            case .edited: base = stem + "_edited"
            case .editData: base = stem + "_editdata"
            case .unrecognized: base = stem + "_extra"
            }
            ext = split(sanitize("x." + ext)).ext
            var name = join(base, ext)
            var number = resource.typeCode
            while !used.insert(key(name)).inserted {
                name = join("\(base)_\(number)", ext)
                number += 1
            }
            return name
        }
    }
}
