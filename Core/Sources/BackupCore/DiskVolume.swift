import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// The app's private folder inside the backup folder.
public enum PrivateFolder {
    public static let name = ".photobackup"
    public static let marker = "backup.json"
    public static let manifest = "manifest.jsonl"
    static let partials = "unfinished"
    static let partialSuffix = ".part"
}

/// A backup folder on a real file system.
public final class DiskVolume: BackupVolume {
    public let root: URL
    private let rootPath: String
    private var privatePath: String { rootPath + "/" + PrivateFolder.name }
    private var partialsPath: String { privatePath + "/" + PrivateFolder.partials }

    public init(root: URL) {
        self.root = root
        rootPath = root.path
    }

    // MARK: Looking

    public func freeBytes() throws -> Int64? {
        #if canImport(Darwin)
        var info = statfs()
        guard statfs(rootPath, &info) == 0 else { throw failure("check free space") }
        return Int64(clamping: info.f_bavail) * Int64(info.f_bsize)
        #else
        var info = statvfs()
        guard statvfs(rootPath, &info) == 0 else { throw failure("check free space") }
        let blockSize = info.f_frsize > 0 ? UInt64(info.f_frsize) : UInt64(info.f_bsize)
        guard blockSize > 0 else { return nil }
        return Int64(clamping: UInt64(info.f_bavail).multipliedReportingOverflow(by: blockSize).partialValue)
        #endif
    }

    private static func modified(_ info: stat) -> Double {
        #if canImport(Darwin)
        let time = info.st_mtimespec
        #else
        let time = info.st_mtim
        #endif
        return Double(time.tv_sec) + Double(time.tv_nsec) / 1e9
    }

    public var blockBytes: Int64 {
        #if canImport(Darwin)
        var info = statfs()
        let size = statfs(rootPath, &info) == 0 ? Int64(info.f_bsize) : 0
        #else
        var info = statvfs()
        let size = statvfs(rootPath, &info) == 0 ? Int64(info.f_frsize) : 0
        #endif
        return max(4096, size)
    }

    public var largestFile: Int64? {
        #if canImport(Darwin)
        (try? root.resourceValues(forKeys: [.volumeMaximumFileSizeKey]))?.volumeMaximumFileSize.map(Int64.init)
        #else
        nil
        #endif
    }

    public func entry(at path: DrivePath) throws -> DriveEntry? {
        try entry(name: path.name, fullPath: full(path))
    }

    private func entry(name: String, fullPath: String) throws -> DriveEntry? {
        var info = stat()
        guard lstat(fullPath, &info) == 0 else {
            if errno == ENOENT || errno == ENOTDIR {
                try requireRoot()
                return nil
            }
            throw failure("look at a file")
        }
        return DriveEntry(name: name, bytes: Int64(info.st_size), isFile: info.st_mode & S_IFMT == S_IFREG,
                          modified: Self.modified(info))
    }

    public func list(_ folder: String) throws -> [DriveEntry] {
        let path = folder.isEmpty ? rootPath : rootPath + "/" + folder
        guard let directory = opendir(path) else {
            if errno == ENOENT || errno == ENOTDIR {
                try requireRoot()
                return []
            }
            throw failure("open a folder")
        }
        defer { closedir(directory) }

        var result: [DriveEntry] = []
        while true {
            errno = 0
            guard let item = readdir(directory) else {
                if errno != 0 { throw failure("list a folder") }
                break
            }
            let name = withUnsafePointer(to: &item.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { String(cString: $0) }
            }
            // Leading dots cover ".", "..", our private folder and the "._" files macOS leaves behind.
            guard !name.hasPrefix("."), let found = try entry(name: name, fullPath: path + "/" + name)
            else { continue }
            result.append(found)
        }
        return result
    }

    public func read(_ path: DrivePath) throws -> Data? {
        guard try entry(at: path) != nil else { return nil }
        var data = Data()
        try readBytes(full(path), bypassCache: false) { data.append($0) }
        return data
    }

    public func read(_ path: DrivePath, _ body: (Data) throws -> Void) throws {
        try readBytes(full(path), bypassCache: false, body)
    }

    // MARK: Verifying

    public func digest(of path: DrivePath, progress: (Int64) throws -> Void) throws -> FileDigest {
        try digest(fullPath: full(path), progress: progress)
    }

    public func digest(ofPartial partial: any PartialFile, progress: (Int64) throws -> Void) throws -> FileDigest {
        try digest(fullPath: disk(partial).path, progress: progress)
    }

    private func digest(fullPath: String, progress: (Int64) throws -> Void) throws -> FileDigest {
        var hasher = StreamHasher()
        try readBytes(fullPath, bypassCache: true) { chunk in
            hasher.update(chunk)
            try progress(Int64(chunk.count))
        }
        return hasher.digest()
    }

    private func readBytes(_ path: String, bypassCache: Bool, _ body: (Data) throws -> Void) throws {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw failure("open a file to read") }
        defer { close(descriptor) }
        #if canImport(Darwin)
        if bypassCache {
            // Without this, a file that was just written can be "read back" from the phone's memory.
            dropCachedPages(descriptor)
            _ = fcntl(descriptor, F_NOCACHE, 1)
        }
        #endif

        let size = 1 << 20
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16384)
        defer { buffer.deallocate() }
        while true {
            let count = systemRead(descriptor, buffer, size)
            if count == 0 { return }
            if count < 0 {
                if errno == EINTR { continue }
                throw failure("read a file")
            }
            // The chunk borrows the buffer, so it must be used before the next read.
            try body(Data(bytesNoCopy: buffer, count: count, deallocator: .none))
        }
    }

    #if canImport(Darwin)
    private func dropCachedPages(_ descriptor: Int32) {
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_size > 0 else { return }
        // In windows, so that very large videos do not need one huge mapping.
        let window: off_t = 256 << 20
        var offset: off_t = 0
        while offset < info.st_size {
            let length = Int(min(window, info.st_size - offset))
            if let pages = mmap(nil, length, PROT_READ, MAP_SHARED, descriptor, offset), pages != MAP_FAILED {
                _ = msync(pages, length, MS_SYNC | MS_INVALIDATE)
                munmap(pages, length)
            }
            offset += window
        }
    }
    #endif

    // MARK: Writing

    public func makePartial() throws -> any PartialFile {
        try makeFolder(PrivateFolder.name + "/" + PrivateFolder.partials)
        let path = partialsPath + "/" + UUID().uuidString + PrivateFolder.partialSuffix
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else { throw failure("create a file") }
        return DiskPartial(path: path, descriptor: descriptor, volume: self)
    }

    public func publish(_ partial: any PartialFile, as path: DrivePath) throws {
        try makeFolder(path.folder)
        let source = try disk(partial).path
        let target = full(path)
        #if canImport(Darwin)
        // Fails instead of replacing if the name is taken. Some drive formats do not support it.
        if renamex_np(source, target, UInt32(RENAME_EXCL)) == 0 { return }
        if errno == EEXIST { throw VolumeError.nameTaken }
        guard errno == ENOTSUP || errno == EINVAL else { throw failure("name a finished file") }
        #endif
        guard try entry(at: path) == nil else { throw VolumeError.nameTaken }
        guard rename(source, target) == 0 else { throw failure("name a finished file") }
    }

    public func appendPrivate(_ data: Data, to name: String, flush: Bool) throws {
        try makeFolder(PrivateFolder.name)
        let descriptor = open(privatePath + "/" + name, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else { throw failure("open the backup list") }
        defer { close(descriptor) }
        try writeAll(data, to: descriptor)
        if flush { try self.flush(descriptor, fully: true) }
    }

    public func removeLeftoverPartials() throws {
        guard let directory = opendir(partialsPath) else {
            if errno == ENOENT { try requireRoot(); return }
            throw failure("open the unfinished folder")
        }
        var names: [String] = []
        while let item = readdir(directory) {
            names.append(withUnsafePointer(to: &item.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { String(cString: $0) }
            })
        }
        closedir(directory)
        for name in names where name.hasSuffix(PrivateFolder.partialSuffix)
            && UUID(uuidString: String(name.dropLast(PrivateFolder.partialSuffix.count))) != nil {
            _ = unlink(partialsPath + "/" + name)
        }
    }

    public func saveFolder(_ folder: String) throws {
        let descriptor = open(folder.isEmpty ? rootPath : rootPath + "/" + folder, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw failure("open a folder") }
        defer { close(descriptor) }
        if fsync(descriptor) == 0 { return }
        // Not every format can do this for a folder, and then there is nothing more to ask for.
        if ![EINVAL, ENOTSUP, EBADF, EISDIR, EACCES, EPERM].contains(errno) { throw failure("save a folder") }
    }

    // MARK: Helpers

    private func full(_ path: DrivePath) -> String { rootPath + "/" + path.text }

    private func disk(_ partial: any PartialFile) throws -> DiskPartial {
        guard let partial = partial as? DiskPartial, partial.volume === self else {
            throw VolumeError.io(code: EINVAL, action: "use a file from another drive")
        }
        return partial
    }

    /// Creates folders one level at a time, refusing to follow links out of the backup folder.
    private func makeFolder(_ folder: String) throws {
        var path = rootPath
        for part in folder.split(separator: "/") {
            path += "/" + part
            if mkdir(path, 0o755) == 0 { continue }
            guard errno == EEXIST else {
                let code = errno
                try requireRoot()
                throw failure("create a folder", code: code)
            }
            var info = stat()
            guard lstat(path, &info) == 0 else { throw failure("look at a folder") }
            guard info.st_mode & S_IFMT == S_IFDIR else { throw VolumeError.notAFolder }
        }
    }

    private func requireRoot() throws {
        var info = stat()
        guard stat(rootPath, &info) == 0 else { throw VolumeError.disconnected }
    }

    fileprivate func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < bytes.count {
                let count = systemWrite(descriptor, bytes.baseAddress! + offset, bytes.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw failure("write a file")
                }
                offset += count
            }
        }
    }

    /// `fully` also asks the drive to empty its own cache, which is slow, so it is used at checkpoints.
    fileprivate func flush(_ descriptor: Int32, fully: Bool) throws {
        #if canImport(Darwin)
        if fully, fcntl(descriptor, F_FULLFSYNC) == 0 { return }
        #endif
        guard fsync(descriptor) == 0 else { throw failure("save to the drive") }
    }

    fileprivate func failure(_ action: String, code: Int32 = errno) -> VolumeError {
        switch code {
        case ENOSPC, EDQUOT: return .full
        case EFBIG: return .fileTooLarge
        case ENXIO, ENODEV, ESTALE: return .disconnected
        default:
            // A pulled cable shows up as many different codes, so check whether the folder is still there.
            var info = stat()
            if stat(rootPath, &info) != 0 { return .disconnected }
            return .io(code: code, action: action)
        }
    }
}

final class DiskPartial: PartialFile, @unchecked Sendable {
    let path: String
    let volume: DiskVolume
    private var descriptor: Int32

    init(path: String, descriptor: Int32, volume: DiskVolume) {
        self.path = path
        self.descriptor = descriptor
        self.volume = volume
    }

    deinit { if descriptor >= 0 { close(descriptor) } }

    func write(_ data: Data) throws { try volume.writeAll(data, to: descriptor) }

    func finish(date: Date?) throws {
        if let date {
            let seconds = date.timeIntervalSince1970
            let time = timespec(tv_sec: Int(seconds.rounded(.down)), tv_nsec: 0)
            // Cosmetic: some formats cannot store very old dates, and the real date is in the list.
            _ = futimens(descriptor, [time, time])
        }
        try volume.flush(descriptor, fully: false)
        let result = close(descriptor)
        descriptor = -1
        guard result == 0 else { throw volume.failure("close a file") }
    }

    func discard() {
        if descriptor >= 0 { close(descriptor); descriptor = -1 }
        _ = unlink(path)
    }
}

private func systemRead(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int) -> Int {
    read(descriptor, buffer, count)
}

private func systemWrite(_ descriptor: Int32, _ buffer: UnsafeRawPointer, _ count: Int) -> Int {
    write(descriptor, buffer, count)
}
