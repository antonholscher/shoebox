import BackupCore
import Foundation
import Photos
import UniformTypeIdentifiers

/// Reads from and deletes in the phone's photo library.
///
/// Nothing here may run on the main actor: Photos calls back on its own queues, and Swift 6 stops the
/// app if a main-actor closure is called from one of them.
struct PhotoLibrary: PhotoSource {
    static let stallLimit: TimeInterval = 90

    var reportsSizes: Bool {
        if #available(iOS 27, *) { true } else { false }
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
        let rough: Int64 = kind == .video
            ? max(1_000_000, Int64(Double(pixels) * 0.8 * max(1, asset.duration)))
            : max(200_000, pixels * 35 / 100)
        return AssetSummary(
            id: asset.localIdentifier, captureDate: asset.creationDate, modificationDate: asset.modificationDate,
            adjustmentDate: asset.adjustmentTimestamp, kind: kind, isFavorite: asset.isFavorite,
            burstID: asset.burstIdentifier, canDelete: asset.canPerform(.delete), roughBytes: rough,
            latitude: asset.location?.coordinate.latitude, longitude: asset.location?.coordinate.longitude)
    }

    private static func asset(_ id: String) throws -> PHAsset {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: fetchOptions()).firstObject
        else { throw SourceError.assetMissing }
        return asset
    }

    func files(of assetID: String) async throws -> AssetFiles {
        let asset = try Self.asset(assetID)
        let resources = PHAssetResource.assetResources(for: asset)
        let types = Set(resources.map(\.type))
        var problem: String?
        if types.isDisjoint(with: [.photo, .video, .alternatePhoto, .audio]) {
            problem = "original missing"
        } else if asset.mediaSubtypes.contains(.photoLive), !types.contains(.pairedVideo) {
            problem = "Live Photo video missing"
        } else if asset.hasAdjustments, types.isDisjoint(with: [.fullSizePhoto, .fullSizeVideo, .fullSizePairedVideo]) {
            problem = "edited version missing"
        }
        return AssetFiles(resources: resources.enumerated().map(Self.describe), problem: problem)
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
        if #available(iOS 27, *) {
            name = resource.filename
            bytes = resource.dataSize.map(Int64.init)
        } else {
            name = resource.originalFilename
        }
        return SourceResource(
            index: index, typeCode: resource.type.rawValue, role: role,
            filename: name?.isEmpty == false ? name : nil, fallbackExtension: type?.preferredFilenameExtension,
            isRAW: type?.conforms(to: .rawImage) ?? false, knownBytes: bytes)
    }

    func stream(
        _ resource: SourceResource, of assetID: String, receive: @escaping @Sendable (Data) throws -> Void
    ) async throws {
        let all = PHAssetResource.assetResources(for: try Self.asset(assetID))
        guard all.indices.contains(resource.index), all[resource.index].type.rawValue == resource.typeCode
        else { throw SourceError.unreadable("This item changed during the backup.") }
        try await ResourceStream(receive: receive).run(all[resource.index])
    }

    // MARK: Deleting

    enum DeletionOutcome: Sendable, Equatable {
        case deleted, declined, noResponse
        case failed(String)
    }

    /// Asks iOS to delete. iOS always shows its own confirmation, once per call.
    /// Gives up waiting after `limit`, because iOS has a bug where it never answers.
    static func delete(_ ids: [String], limit: Duration = .seconds(600)) async -> DeletionOutcome {
        await withCheckedContinuation { continuation in
            let once = Once(continuation)
            PHPhotoLibrary.shared().performChanges({ @Sendable in
                PHAssetChangeRequest.deleteAssets(PHAsset.fetchAssets(withLocalIdentifiers: ids, options: fetchOptions()))
            }, completionHandler: { @Sendable success, error in
                if success {
                    once.resume(.deleted)
                } else if (error as? PHPhotosError)?.code == .userCancelled {
                    once.resume(.declined)
                } else {
                    let error = error as NSError?
                    once.resume(.failed("\(error?.domain ?? "Photos") \(error?.code ?? 0)"))
                }
            })
            Task.detached {
                try? await Task.sleep(for: limit)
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
}

private final class Once<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?
    init(_ continuation: CheckedContinuation<Value, Never>) { self.continuation = continuation }

    func resume(_ value: Value) {
        let waiting = lock.withLock { () -> CheckedContinuation<Value, Never>? in
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(returning: value)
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
    private var lastActivity = Date()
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
                timer.schedule(deadline: .now() + 10, repeating: 10)
                timer.setEventHandler { [weak self] in self?.checkForStall() }
                self.timer = timer
                timer.resume()
            }
        }
    }

    private func deliver(_ data: Data) {
        let failure: (any Error)? = lock.withLock {
            guard !finished else { return nil }
            lastActivity = Date()
            do {
                try autoreleasepool { try receive(data) }
                lastActivity = Date()
                return nil
            } catch { return error }
        }
        if let failure { end(failure, cancel: true) }
    }

    private func checkForStall() {
        let stalled = lock.withLock { !finished && Date().timeIntervalSince(lastActivity) > PhotoLibrary.stallLimit }
        if stalled { end(SourceError.stalled, cancel: true) }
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
