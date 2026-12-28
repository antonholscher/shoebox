import BackupCore
import CoreLocation
import Foundation
import Photos
import Synchronization
import UIKit
import UniformTypeIdentifiers

/// Reads from and deletes in the phone's photo library.
///
/// Nothing here may run on the main actor: Photos calls back on its own queues, and Swift 6 stops the
/// app if a main-actor closure is called from one of them.
struct PhotoLibrary: PhotoSource {
    /// Seconds without any data before a file is given up.
    static let stallLimit = 90

    /// A point in the library's history, to tell whether anything has changed since.
    struct Mark: @unchecked Sendable {
        private let token = PHPhotoLibrary.shared().currentChangeToken

        func hasChanges() -> Bool {
            guard let changes = try? PHPhotoLibrary.shared().fetchPersistentChanges(since: token) else { return true }
            for _ in changes { return true }
            return false
        }
    }

    var reportsSizes: Bool {
        #if IOS_26_SDK
        false
        #else
        if #available(iOS 27, *) { true } else { false }
        #endif
    }

    private static func fetchOptions() -> PHFetchOptions {
        let options = PHFetchOptions()
        options.includeAllBurstAssets = true
        // Only has an effect when the user has turned off the lock on the Hidden album.
        options.includeHiddenAssets = true
        options.includeAssetSourceTypes = [.typeUserLibrary]
        return options
    }

    func assets() async throws -> [AssetSummary] {
        let found = PHAsset.fetchAssets(with: Self.fetchOptions())
        var result: [AssetSummary] = []
        result.reserveCapacity(found.count)
        for index in 0..<found.count {
            autoreleasepool { result.append(Self.summary(found.object(at: index))) }
        }
        return result
    }

    private static func summary(_ asset: PHAsset) -> AssetSummary {
        let kind: MediaKind = switch asset.mediaType {
        case .image: .photo
        case .video: .video
        default: .other
        }
        let pixels = Int64(asset.pixelWidth) * Int64(asset.pixelHeight)
        // Generous guesses, used only when iOS does not report sizes: 0.35 bytes per photo pixel and
        // about 0.8 bytes per video pixel per second, which matches 4K60 HEVC at roughly 6.6 MB/s.
        // Slo-mo holds several times as many frames. ProRes cannot be recognised here.
        let frames = asset.mediaSubtypes.contains(.videoHighFrameRate) ? 5.0 : 1
        let rough: Int64 = kind == .video
            ? max(1_000_000, Int64(Double(pixels) * 0.8 * frames * max(1, asset.duration)))
            : max(200_000, pixels * 35 / 100)
        #if IOS_26_SDK
        let adjusted: Date? = nil
        #else
        let adjusted = asset.adjustmentTimestamp
        #endif
        return AssetSummary(
            id: asset.localIdentifier, captureDate: asset.creationDate, modificationDate: asset.modificationDate,
            adjustmentDate: adjusted, kind: kind, isFavorite: asset.isFavorite,
            burstID: asset.burstIdentifier, canDelete: asset.canPerform(.delete), roughBytes: rough,
            latitude: asset.location?.coordinate.latitude, longitude: asset.location?.coordinate.longitude)
    }

    private static func asset(_ id: String) throws -> PHAsset {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: fetchOptions()).firstObject
        else { throw SourceError.assetMissing }
        return asset
    }

    // The pools matter: a scan makes tens of thousands of these calls without a pause.
    func files(of assetID: String) async throws -> AssetFiles {
        let start = ContinuousClock.now
        defer {
            let took = ContinuousClock.now - start
            if took > .seconds(1) { Diagnostics.log("Photos took \(took.components.seconds) s to list an item") }
        }
        return try autoreleasepool { try Self.listFiles(of: assetID) }
    }

    private static let samples = Mutex(0)

    private static func listFiles(of assetID: String) throws -> AssetFiles {
        let asset = try asset(assetID)
        let resources = PHAssetResource.assetResources(for: asset)
        let types = Set(resources.map(\.type))
        var problem: String?
        if types.isDisjoint(with: [.photo, .video, .alternatePhoto, .audio]) {
            problem = "original missing"
        } else if asset.mediaSubtypes.contains(.photoLive), !types.contains(.pairedVideo) {
            problem = "Live Photo video missing"
        } else if asset.hasAdjustments, types.isDisjoint(with: [.fullSizePhoto, .fullSizeVideo, .fullSizePairedVideo]) {
            problem = "edited version missing"
            // Slo-mo may always look like this; the log from a real phone will tell.
            if samples.withLock({ $0 += 1; return $0 }) <= 5 {
                Diagnostics.log("edited version missing: subtypes=\(asset.mediaSubtypes.rawValue) files=\(types.map(\.rawValue).sorted())")
            }
        }
        return AssetFiles(resources: resources.enumerated().map(describe), problem: problem)
    }

    private static func describe(_ index: Int, _ resource: PHAssetResource) -> SourceResource {
        let role: ResourceRole = switch resource.type {
        case .photo, .video, .audio, .alternatePhoto, .pairedVideo, .photoProxy: .original
        case .fullSizePhoto, .fullSizeVideo, .fullSizePairedVideo: .edited
        case .adjustmentData, .adjustmentBasePhoto, .adjustmentBaseVideo, .adjustmentBasePairedVideo: .editData
        @unknown default: .unrecognized
        }
        let type = UTType(resource.uniformTypeIdentifier)
        var name: String?
        var bytes: Int64?
        #if IOS_26_SDK  // Only the simulator test builds this way; see ci.yml.
        name = resource.originalFilename
        #else
        if #available(iOS 27, *) {
            name = resource.filename
            bytes = resource.dataSize.map(Int64.init)
        } else {
            name = resource.originalFilename
        }
        #endif
        return SourceResource(
            index: index, typeCode: resource.type.rawValue, role: role,
            filename: name?.isEmpty == false ? name : nil, fallbackExtension: type?.preferredFilenameExtension,
            isRAW: type?.conforms(to: .rawImage) ?? false, knownBytes: bytes)
    }

    func stream(
        _ resource: SourceResource, of assetID: String, receive: @escaping @Sendable (Data) throws -> Void
    ) async throws {
        let found = try autoreleasepool {
            let all = PHAssetResource.assetResources(for: try Self.asset(assetID))
            guard all.indices.contains(resource.index), all[resource.index].type.rawValue == resource.typeCode
            else { throw SourceError.unreadable("This item changed during the backup.") }
            return all[resource.index]
        }
        try await ResourceStream(receive: receive).run(found)
    }

    // MARK: Deleting

    enum DeletionOutcome: Sendable, Equatable {
        case deleted, declined, noResponse
        case failed(String)
    }

    /// Asks iOS to delete. iOS always shows its own confirmation, once per call.
    /// Gives up after ten minutes, because iOS has a bug where it never answers. Time while the app is not
    /// active hardly counts, because the question is then probably still open. `onLate` gets an answer
    /// that arrives after giving up.
    static func delete(_ ids: [String], onLate: @escaping @Sendable (DeletionOutcome) -> Void) async -> DeletionOutcome {
        await withCheckedContinuation { continuation in
            let once = Once(continuation)
            PHPhotoLibrary.shared().performChanges({ @Sendable in
                PHAssetChangeRequest.deleteAssets(PHAsset.fetchAssets(withLocalIdentifiers: ids, options: fetchOptions()))
            }, completionHandler: { @Sendable success, error in
                let outcome: DeletionOutcome
                if success {
                    outcome = .deleted
                } else if (error as? PHPhotosError)?.code == .userCancelled {
                    outcome = .declined
                } else {
                    let error = error as NSError?
                    outcome = .failed("\(error?.domain ?? "Photos") \(error?.code ?? 0)")
                }
                if !once.resume(outcome) { onLate(outcome) }
            })
            Task.detached {
                // Short naps, so that time spent suspended does not count.
                var active = 0, total = 0
                while active < 600, total < 3600 {
                    try? await Task.sleep(for: .seconds(1))
                    total += 1
                    if await MainActor.run(body: { UIApplication.shared.applicationState == .active }) { active += 1 }
                }
                once.resume(.noResponse)
            }
        }
    }

    /// Which of these are still in the library.
    static func remaining(of ids: [String]) async -> Set<String> {
        let found = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: fetchOptions())
        var result = Set<String>()
        for index in 0..<found.count { result.insert(found.object(at: index).localIdentifier) }
        return result
    }

    // MARK: Putting back

    enum AddError: Error { case noRoom, refused }

    /// Adds an item from the drive to the library, with its date, place and favourite mark, and returns
    /// its new identifier. Every file is copied to the phone and checked before Photos gets it.
    static func add(_ item: GalleryItem, from drive: ConnectedDrive) async throws -> String {
        defer { withExtendedLifetime(drive) {} }
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("Putting back", isDirectory: true)
        // Only one item is put back at a time, so anything here is left over from a crash.
        try? manager.removeItem(at: root)
        defer { try? manager.removeItem(at: root) }
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        // Photos makes its own copy, so for a moment there are two.
        let room = try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        if let room, room < item.bytes * 2 + 100_000_000 { throw AddError.noRoom }

        // Everything first, so that an edit can still be undone. If Photos refuses, what is shown.
        let everything = item.files.compactMap { file in PHAssetResourceType(rawValue: file.typeCode).map { (file, $0) } }
        var visible: [(FileRecord, PHAssetResourceType)] = [(item.file, item.isVideo ? .video : .photo)]
        if let motion = item.motion { visible.append((motion, .pairedVideo)) }
        var urls: [DrivePath: URL] = [:]
        for (file, _) in everything + visible where urls[file.path] == nil {
            let url = root.appendingPathComponent(FileNaming.join("\(urls.count)", FileNaming.split(file.path.name).ext))
            try drive.backup.copyOut(file, to: url)
            urls[file.path] = url
        }
        if everything.count == item.files.count,
           PHAssetCreationRequest.supportsAssetResourceTypes(everything.map { NSNumber(value: $0.1.rawValue) }) {
            do { return try await create(item, everything, urls) } catch {
                Diagnostics.log("Photos refused the full set \(everything.map(\.1.rawValue).sorted()): \(Diagnostics.code(error))")
            }
        }
        return try await create(item, visible, urls)
    }

    private static func create(
        _ item: GalleryItem, _ files: [(FileRecord, PHAssetResourceType)], _ urls: [DrivePath: URL]
    ) async throws -> String {
        let main = item.files.first { $0.role == .original }?.originalName ?? item.file.path.name
        let parts = files.compactMap { file, type in
            urls[file.path].map { (url: $0, type: type, name: FileNaming.join(FileNaming.split(main).stem, FileNaming.split(file.path.name).ext)) }
        }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, any Error>) in
            let result = NewID()
            PHPhotoLibrary.shared().performChanges({ @Sendable in
                let request = PHAssetCreationRequest.forAsset()
                for part in parts {
                    let options = PHAssetResourceCreationOptions()
                    options.originalFilename = part.name
                    options.shouldMoveFile = false
                    request.addResource(with: part.type, fileURL: part.url, options: options)
                }
                request.creationDate = item.date
                request.isFavorite = item.isFavorite
                if let latitude = item.latitude, let longitude = item.longitude {
                    request.location = CLLocation(latitude: latitude, longitude: longitude)
                }
                result.value.withLock { $0 = request.placeholderForCreatedAsset?.localIdentifier }
            }, completionHandler: { @Sendable success, error in
                if success, let id = result.value.withLock({ $0 }) { continuation.resume(returning: id) } else {
                    continuation.resume(throwing: error ?? AddError.refused)
                }
            })
        }
    }
}

private final class NewID: Sendable {
    let value = Mutex<String?>(nil)
}

private final class Once<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?
    init(_ continuation: CheckedContinuation<Value, Never>) { self.continuation = continuation }

    /// False if there already was an answer.
    @discardableResult
    func resume(_ value: Value) -> Bool {
        let waiting = lock.withLock { () -> CheckedContinuation<Value, Never>? in
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(returning: value)
        return waiting != nil
    }
}

/// One file being read from Photos. Holding the lock while data is written keeps chunks in order and
/// guarantees that none arrives after the stream has ended.
private final class ResourceStream: @unchecked Sendable {
    private let lock = NSLock()
    private let receive: @Sendable (Data) throws -> Void
    private var continuation: CheckedContinuation<Void, any Error>?
    private var request: PHAssetResourceDataRequestID?
    private var finished = false
    private var quietTicks = 0
    private var timer: (any DispatchSourceTimer)?

    init(receive: @escaping @Sendable (Data) throws -> Void) { self.receive = receive }

    func run(_ resource: PHAssetResource) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            lock.withLock { self.continuation = continuation }
            let options = PHAssetResourceRequestOptions()
            // The app never goes online. Originals that are only in iCloud fail and are reported.
            options.isNetworkAccessAllowed = false
            let id = PHAssetResourceManager.default().requestData(
                for: resource, options: options,
                dataReceivedHandler: { @Sendable [self] data in deliver(data) },
                completionHandler: { @Sendable [self] error in end(error.map(Self.translate)) })
            lock.withLock {
                request = id
                guard !finished else { return }
                let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
                timer.schedule(deadline: .now() + 1, repeating: 1)
                timer.setEventHandler { [weak self] in self?.tick() }
                self.timer = timer
                timer.resume()
            }
        }
    }

    private func deliver(_ data: Data) {
        let failure: (any Error)? = lock.withLock {
            guard !finished else { return nil }
            do {
                try autoreleasepool { try receive(data) }
                quietTicks = 0
                return nil
            } catch { return error }
        }
        if let failure { end(failure, cancel: true) }
    }

    /// Counts ticks rather than reading the clock, so time spent suspended is not mistaken for a stall.
    private func tick() {
        let failure: (any Error)? = lock.withLock {
            guard !finished else { return nil }
            quietTicks += 1
            if quietTicks > PhotoLibrary.stallLimit { return SourceError.stalled }
            // An empty delivery lets the receiver stop the stream even while no data arrives.
            do { try receive(Data()); return nil } catch { return error }
        }
        if let failure { end(failure, cancel: true) }
    }

    private func end(_ error: (any Error)?, cancel: Bool = false) {
        let (waiting, id) = lock.withLock { () -> (CheckedContinuation<Void, any Error>?, PHAssetResourceDataRequestID?) in
            guard !finished else { return (nil, nil) }
            finished = true
            timer?.cancel()
            timer = nil
            defer { continuation = nil }
            return (continuation, request)
        }
        guard let waiting else { return }
        if cancel, let id { PHAssetResourceManager.default().cancelDataRequest(id) }
        if let error { waiting.resume(throwing: error) } else { waiting.resume() }
    }

    private static func translate(_ error: any Error) -> any Error {
        if (error as? PHPhotosError)?.code == .networkAccessRequired { return SourceError.notOnPhone }
        let error = error as NSError
        return SourceError.unreadable("Photos could not read this item (\(error.domain) \(error.code)).")
    }
}
