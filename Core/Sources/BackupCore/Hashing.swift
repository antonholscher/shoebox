import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

struct StreamHasher {
    private var hasher = SHA256()
    private(set) var bytes: Int64 = 0

    mutating func update(_ data: Data) {
        hasher.update(data: data)
        bytes += Int64(data.count)
    }

    func digest() -> FileDigest {
        FileDigest(sha256: hasher.finalize().map { byte in
            let hex = String(byte, radix: 16)
            return hex.count == 1 ? "0" + hex : hex
        }.joined(), bytes: bytes)
    }
}

public struct FileDigest: Hashable, Codable, Sendable {
    public var sha256: String
    public var bytes: Int64

    public init(sha256: String, bytes: Int64) {
        self.sha256 = sha256
        self.bytes = bytes
    }
}

/// A value shared with callbacks that may arrive on another thread.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    @discardableResult
    func with<R>(_ body: (inout Value) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}
