import BackupCore
import Foundation
import Observation
import Photos
import UIKit

@MainActor @Observable
final class AppModel {
    static let shared = AppModel()
    /// Reports of iOS failing on very large deletions start at around ten thousand items.
    static let deletionBatch = 2_000

    enum Activity: Equatable {
        case idle
        case opening
        case scanning(BackupProgress?)
        case backingUp(BackupProgress)
        case checking(BackupProgress?)
        case deleting(done: Int, total: Int)
    }

    enum Screen: Hashable { case backup, memories }

    enum SaveState: Equatable {
        case saving, saved, alreadyThere
        case failed(String)
    }

    struct DeletionResult: Equatable {
        var removed = 0
        var bytes: Int64 = 0
        var message: String?
        /// iOS has not answered; its question may still be open.
        var isOpen = false
    }

    private(set) var photoAccess = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    private(set) var drive: ConnectedDrive?
    private(set) var plan: BackupPlan?
    private(set) var activity: Activity = .idle
    private(set) var report: BackupReport?
    private(set) var review: DeletionReview?
    private(set) var deletion: DeletionResult?
    private(set) var background: BackgroundLease.Status = .waiting
    /// After iOS fails to answer a deletion, further ones would hang until the app restarts.
    private(set) var deletionBlocked = false
    /// Why the last look at the drive failed, while the drive is still connected.
    private(set) var scanError: String?
    /// The years the current review covers; nil means all.
    private(set) var reviewedYears: Set<Int>?
    /// The last run was cut short because the app was in the background without permission to go on.
    private(set) var pausedInBackground = false
    /// Items whose originals turned out to be only in iCloud, so the plan can explain them.
    private(set) var onlyInICloud: Set<String> = []
    /// Why the last check of what can be removed failed.
    private(set) var reviewError: String?
    var alert: String?
    var tab = Screen.backup
    var isPicking = false
    private(set) var itemsOnDrive = 0
    /// Goes up whenever the drive may hold something new to browse.
    private(set) var contents = 0
    /// What became of photos put back on the phone, by the item's file on the drive.
    private(set) var saves: [String: SaveState] = [:]
    /// True until Photos has answered, even if the drive is gone by then.
    private(set) var isSaving = false
    private var startWhenReady = false
    private var needsRescan = false
    /// Set after an absence, when photos may have been taken or edited.
    private var mayHaveChanged = false
    private var mark: PhotoLibrary.Mark?
    private let listings = ListingCache()
    private var reportDrive: UUID?

    /// The latest question to iOS about deleting, in case its answer comes after the app gave up.
    private struct OpenQuestion {
        var total: Int
        var left: [DeletionReview.Item] = []
        var isAnswered = false
    }
    private var openQuestion: OpenQuestion?
    private var wantsReview = false

    private let library = PhotoLibrary()
    private var stop = StopSignal()
    private var lease: BackgroundLease?
    private var watcher: Task<Void, Never>?
    private var wentToBackground = false
    private var lastHeartbeat = Date.distantPast

    var isBusy: Bool { activity != .idle }
    var hasPhotoAccess: Bool { photoAccess == .authorized }

    // MARK: Getting ready

    func becameActive() {
        photoAccess = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        watcher?.cancel()
        watcher = Task { [weak self] in
            // iOS does not announce that a drive was plugged in, so look while the app is open.
            while !Task.isCancelled {
                await self?.checkDrive()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func enteredBackground() {
        watcher?.cancel()
        wentToBackground = true
        mayHaveChanged = true
        if isBusy { Diagnostics.log("left the app while busy, background=\(background)") }
    }

    func requestPhotoAccess() async {
        photoAccess = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        await scanIfPossible()
    }

    private func checkDrive() async {
        guard !isBusy else { return }
        if let drive {
            let backup = drive.backup
            let connected = await Task.detached { backup.isStillConnected() }.value
            guard !isBusy else { return }
            if !connected {
                Diagnostics.log("drive gone")
                forgetDrive()
                return
            }
            if mayHaveChanged {
                mayHaveChanged = false
                let mark = mark
                let free = plan?.freeBytes
                // Files may also have been added to or removed from the drive.
                if await Task.detached(operation: {
                    (mark?.hasChanges() ?? true) || (try? backup.volume.freeBytes()) != free
                }).value { needsRescan = true }
            }
            // Not while browsing: a scan after every photo put back would only slow the drive down.
            if needsRescan, review == nil, !isBusy, tab == .backup { await scanIfPossible() }
        } else {
            guard TestSupport.isActive || DriveAccess.hasPickedBefore else { return }
            let found = TestSupport.isActive
                ? try? await DriveAccess.open(picked: TestSupport.makeDrive())
                : await Task.detached { await DriveAccess.reopen() }.value
            // The user may have picked a drive in the meantime.
            guard !isBusy, drive == nil, let found else { return }
            use(found)
            await scanIfPossible()
        }
    }

    func pick(_ result: Result<URL, any Error>) async {
        while case .scanning = activity {
            stop.stop()
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard !isBusy else { return }
        switch result {
        case .failure(let error): alert = error.localizedDescription
        case .success(let url):
            activity = .opening
            do {
                let new = try await Task.detached { try await DriveAccess.open(picked: url) }.value
                activity = .idle
                use(new)
                await scanIfPossible()
            } catch BackupDrive.OpenError.madeByNewerVersion {
                activity = .idle
                alert = "This backup was made by a newer version of the app. Update the app to use it."
            } catch {
                activity = .idle
                Diagnostics.log("open failed: \(Diagnostics.code(error))")
                alert = (error as? DriveAccessError)?.errorDescription ?? "The drive could not be opened. "
                    + "Make sure it is not write-protected. Drives formatted as NTFS can only be read by iPhone; use exFAT."
            }
        }
    }

    private func use(_ new: ConnectedDrive) {
        drive = new
        plan = nil; review = nil; scanError = nil; reviewError = nil
        if reportDrive != new.backup.id { report = nil }
        saves = [:]
        contents += 1
        Diagnostics.log("drive connected")
    }

    func forgetDrive() {
        drive = nil
        plan = nil; review = nil; scanError = nil
    }

    /// From the Action button, Shortcuts or Siri.
    func requestBackup() async {
        switch activity {
        case .backingUp, .checking, .deleting: return
        case .idle, .opening, .scanning:
            tab = .backup
            startWhenReady = true
            await scanIfPossible()
        }
    }

    func scanIfPossible() async {
        guard hasPhotoAccess, let drive, !isBusy else { return }
        activity = .scanning(nil)
        scanError = nil
        needsRescan = false
        stop = StopSignal()
        let engine = BackupEngine(source: library, drive: drive.backup, listings: listings), stop = stop
        let started = Date()
        // A locked phone would suspend the app before a requested backup could begin.
        UIApplication.shared.isIdleTimerDisabled = true
        mark = await Task.detached { PhotoLibrary.Mark() }.value
        do {
            let report: ProgressHandler = { [weak self] progress in
                Task { @MainActor in
                    if case .scanning = self?.activity { self?.activity = .scanning(progress) }
                }
            }
            let (plan, count) = try await Task.detached {
                defer { withExtendedLifetime(drive) {} }
                return (try await engine.plan(stop: stop, progress: report), drive.backup.itemCount)
            }.value
            self.plan = plan
            itemsOnDrive = count
            Diagnostics.log("scan: \(plan.new.count) new, \(plan.alreadyBackedUp.count) known, \(plan.newBytes) bytes, "
                + "estimate=\(plan.isEstimate), \(Int(Date().timeIntervalSince(started))) s")
        } catch is CancellationError {
            needsRescan = true
        } catch {
            Diagnostics.log("scan failed: \(Diagnostics.code(error))")
            let backup = drive.backup
            if await Task.detached(operation: { backup.isStillConnected() }).value {
                // Keep the drive: reopening it by itself would only fail again, over and over.
                plan = nil
                scanError = "The drive is connected but could not be read completely. It may be damaged. Check it on a computer, or use another drive."
            } else {
                forgetDrive()
            }
        }
        activity = .idle
        UIApplication.shared.isIdleTimerDisabled = false
        if startWhenReady, plan != nil {
            // iOS only grants background time to an app that is on screen. A task of its own, because the
            // one running this may have been cancelled.
            Task {
                await waitUntilActive()
                guard startWhenReady, !isBusy, let plan else { return }
                startWhenReady = false
                let verdict = plan.verdict(for: .everything)
                if !plan.new.isEmpty, verdict == .fits || verdict == .unknown { backUp(.everything) }
            }
        }
    }

    // MARK: Backing up

    func backUp(_ scope: BackupScope) {
        guard !isBusy, let drive, let plan else { return }
        let assets = plan.selection(scope)
        guard !assets.isEmpty else { return }
        report = nil; review = nil; deletion = nil
        reportDrive = drive.backup.id
        startWhenReady = false
        pausedInBackground = false
        let limit = if case .oldestFitting(let bytes) = scope { bytes } else { Int64.max }
        background = .waiting
        activity = .backingUp(BackupProgress(phase: .copying, done: 0, total: assets.count, fraction: 0))
        stop = StopSignal()
        let stop = stop
        UIApplication.shared.isIdleTimerDisabled = true
        let lease = startLease("Copying photos to \(drive.name)", stop: stop)
        let engine = BackupEngine(source: library, drive: drive.backup)
        let started = Date()
        Diagnostics.log("backup started: \(assets.count) items")

        let onProgress: ProgressHandler = { [weak self] progress in
            Task { @MainActor in self?.show(progress) }
        }
        Task {
            let result = await Task.detached {
                // Holds on to iOS's permission for the drive until the work is done.
                defer { withExtendedLifetime(drive) {} }
                return await engine.run(assets, limit: limit, stop: stop, progress: onProgress)
            }.value
            let seconds = max(1, Date().timeIntervalSince(started))
            Diagnostics.log("backup ended: copied=\(result.copied) known=\(result.recognized) icloud=\(result.notOnPhone.count) "
                + "failed=\(result.failures.count) incomplete=\(result.incomplete) left=\(result.remaining) stop=\(result.stop.map { "\($0)" } ?? "none") "
                + "\(result.copiedBytes / 1_000_000) MB in \(Int(seconds)) s; \(Diagnostics.deviceState())")
            for reason in Set(result.failures.map(\.reason)) { Diagnostics.log("failure: \(reason)") }
            lease.finish(success: result.stop == nil || result.stop == .reachedLimit)
            self.lease = nil
            UIApplication.shared.isIdleTimerDisabled = false
            report = result
            contents += 1
            onlyInICloud.formUnion(result.notOnPhone)
            activity = .idle
            if result.stop == .driveDisconnected { forgetDrive() } else { await scanIfPossible() }
        }
    }

    /// Asks iOS to let the current work go on when the user leaves the app.
    private func startLease(_ title: String, stop: StopSignal) -> BackgroundLease {
        background = .waiting
        let lease = BackgroundLease(title: title, onChange: { [weak self] in self?.background = $0 }, onExpire: { [weak self] in
            // With the app in front, the work simply carries on.
            guard UIApplication.shared.applicationState != .active else { return false }
            if case .backingUp = self?.activity { self?.pausedInBackground = true }
            stop.stop()
            return true
        })
        self.lease = lease
        background = lease.status
        return lease
    }

    private func show(_ progress: BackupProgress) {
        guard case .backingUp(let shown) = activity, progress.fraction >= shown.fraction else { return }
        activity = .backingUp(progress)
        lease?.update(fraction: progress.fraction, moved: progress.bytesMoved, subtitle: "\(progress.done) of \(progress.total)")
        if Date().timeIntervalSince(lastHeartbeat) > 30 {
            lastHeartbeat = Date()
            Diagnostics.log("running: \(progress.done)/\(progress.total) moved=\(progress.bytesMoved / 1_000_000) MB "
                + "background=\(background) \(Diagnostics.deviceState())")
        }
    }

    func stopWork() {
        startWhenReady = false
        stop.stop()
    }

    // MARK: Freeing space

    func clearReview() {
        wantsReview = false
        guard !isBusy else { return }
        review = nil
        // After an unplugged cable the home screen still has to show it.
        if drive != nil { reviewError = nil }
    }

    func reviewDeletion(years: Set<Int>?) async {
        guard !isBusy, let drive else { return }
        review = nil; deletion = nil; reviewError = nil
        wantsReview = true
        reviewedYears = years
        activity = .checking(nil)
        stop = StopSignal()
        let engine = BackupEngine(source: library, drive: drive.backup), stop = stop
        let lease = startLease("Checking the copies on \(drive.name)", stop: stop)
        UIApplication.shared.isIdleTimerDisabled = true
        do {
            let report: ProgressHandler = { [weak self] progress in
                Task { @MainActor in
                    guard let self, case .checking = self.activity else { return }
                    self.activity = .checking(progress)
                    self.lease?.update(fraction: progress.fraction, moved: progress.bytesMoved, subtitle: "\(progress.done) of \(progress.total)")
                }
            }
            let found = try await Task.detached {
                defer { withExtendedLifetime(drive) {} }
                return try await engine.reviewDeletion(years: years, stop: stop, progress: report)
            }.value
            if wantsReview { review = found }
            lease.finish(success: found.notChecked == 0 && !found.photosNotResponding)
            Diagnostics.log("review: \(found.ready.count) ready, \(found.notChecked) not reached, kept \(found.kept.map { "\($0.key.rawValue)=\($0.value)" }.sorted())")
        } catch is CancellationError {
        } catch {
            Diagnostics.log("review failed: \(Diagnostics.code(error))")
            reviewError = "The drive could not be read completely, so nothing was removed. Plug it in again and retry."
        }
        lease.finish(success: false)
        self.lease = nil
        UIApplication.shared.isIdleTimerDisabled = false
        activity = .idle
        // The check may have found copies that must be saved again.
        needsRescan = true
    }

    func deleteReviewed() async {
        guard !isBusy, !deletionBlocked, let drive, let items = review?.ready, !items.isEmpty else { return }
        let engine = BackupEngine(source: library, drive: drive.backup)
        var result = DeletionResult()
        stop = StopSignal()
        let stop = stop
        activity = .deleting(done: 0, total: items.count)
        UIApplication.shared.isIdleTimerDisabled = true

        for start in stride(from: 0, to: items.count, by: Self.deletionBatch) {
            if stop.isStopped { result.message = "The rest was kept on your iPhone."; break }
            // Bursts can straddle a batch edge; the check then keeps them, and a later review offers them.
            let batch = Array(items[start..<min(start + Self.deletionBatch, items.count)])
            var safe: [DeletionReview.Item]
            do {
                // iOS can only ask its question while the app is on screen. The check is repeated if the
                // user left during it, because anything may have happened since.
                repeat {
                    await waitUntilActive()
                    safe = try await Task.detached {
                        defer { withExtendedLifetime(drive) {} }
                        return try await engine.confirmDeletion(batch)
                    }.value
                } while UIApplication.shared.applicationState != .active
            } catch {
                Diagnostics.log("last check failed: \(Diagnostics.code(error))")
                result.message = "The drive was disconnected, so the rest was kept on your iPhone."
                break
            }
            if stop.isStopped { result.message = "The rest was kept on your iPhone."; break }
            guard !safe.isEmpty else { continue }
            let ids = safe.map(\.summary.id)
            wentToBackground = false
            let began = Date()
            openQuestion = OpenQuestion(total: items.count)
            let outcome = await PhotoLibrary.delete(ids, onLate: { [weak self] outcome in
                Task { await self?.lateAnswer(outcome) }
            })
            // Trust what is left in the library, not only the answer.
            let left = await PhotoLibrary.remaining(of: ids)
            let gone = safe.filter { !left.contains($0.summary.id) }
            result.removed += gone.count
            result.bytes += gone.reduce(0) { $0 + $1.bytes }
            Diagnostics.log("delete \(ids.count): \(outcome), gone=\(gone.count), \(Int(Date().timeIntervalSince(began))) s with prompt")
            activity = .deleting(done: result.removed, total: items.count)

            switch outcome {
            case .deleted: continue
            case .declined:
                result.message = wentToBackground
                    ? "iOS closed the question because the app left the screen. The rest was kept."
                    : "The rest was kept on your iPhone."
            case .noResponse where openQuestion?.isAnswered == true:
                result.message = "The rest was kept on your iPhone."
            case .noResponse:
                deletionBlocked = true
                openQuestion?.left = safe.filter { left.contains($0.summary.id) }
                result.isOpen = true
                result.message = "If iOS is still asking whether to delete, answer it. Otherwise close the app completely, "
                    + "open it again and retry. Your photos are safe on the drive."
            case .failed(let code):
                result.message = "iOS could not remove some photos (\(code)). Try again, or one year at a time."
            }
            break
        }
        UIApplication.shared.isIdleTimerDisabled = false
        if result.removed == 0, result.message == nil {
            result.message = "The photos changed since the check, so all of them were kept. Check again to continue."
        }
        review = nil
        deletion = result
        activity = .idle
        await scanIfPossible()
    }

    func dismissDeletion() { deletion = nil }
    func dismissReport() { report = nil }

    /// iOS answered after the app had given up waiting, so correct what was said then.
    private func lateAnswer(_ outcome: PhotoLibrary.DeletionOutcome) async {
        openQuestion?.isAnswered = true
        guard let question = openQuestion else { return }
        // Only those that were still there when the app gave up; the others have been counted.
        let left = await PhotoLibrary.remaining(of: question.left.map(\.summary.id))
        let gone = question.left.filter { !left.contains($0.summary.id) }
        Diagnostics.log("late answer: \(outcome), gone=\(gone.count)")
        deletionBlocked = false
        needsRescan = true
        guard var result = deletion, result.isOpen else { return }
        result.isOpen = false
        result.removed += gone.count
        result.bytes += gone.reduce(0) { $0 + $1.bytes }
        result.message = result.removed < question.total ? "The rest was kept on your iPhone." : nil
        deletion = result
    }

    // MARK: Memories

    /// Puts a photo from the drive back in the phone's library. The drive is only read.
    func save(_ item: GalleryItem) async {
        guard let drive, canSave else { return }
        guard hasPhotoAccess else {
            saves[item.id] = .failed("Allow access to all photos on the Backup tab first.")
            return
        }
        guard !deletionBlocked else {
            saves[item.id] = .failed("Photos has not answered an earlier question. Close the app completely, open it again and retry.")
            return
        }
        isSaving = true
        defer { isSaving = false }
        saves[item.id] = .saving
        let known = item.assets + [Self.savedAs[item.file.sha256]].compactMap(\.self)
        let result: SaveState
        if await PhotoLibrary.remaining(of: known).isEmpty {
            do {
                Self.savedAs[item.file.sha256] = try await PhotoLibrary.add(item, from: drive)
                result = .saved
                // To Photos it is a new item. The next backup recognises it by its contents.
                needsRescan = true
            } catch {
                Diagnostics.log("save failed: \(Diagnostics.code(error))")
                result = .failed(Self.explain(error))
            }
        } else {
            result = .alreadyThere
        }
        // Another drive may have been chosen in the meantime.
        if saves[item.id] == .saving { saves[item.id] = result }
    }

    var canSave: Bool {
        switch activity {
        case .idle, .scanning: !isSaving
        default: false
        }
    }

    /// Whether a photo may be on the phone without the app knowing, as after moving to a new iPhone.
    var mayMissDuplicates: Bool { plan.map { $0.alreadyBackedUp.isEmpty && !$0.new.isEmpty } ?? false }

    /// Forgets how earlier attempts ended, because photos may have been removed since.
    func forgetSaves() { saves = saves.filter { $0.value == .saving } }

    /// The identifiers iOS gave to photos put back, by contents. Kept until the next backup and beyond, so
    /// that none is put back twice.
    private static var savedAs: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: "putBack") as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: "putBack") }
    }

    private static func explain(_ error: any Error) -> String {
        switch error {
        case BackupDrive.CopyOutError.damaged: "The copy on the drive is damaged, so it was not saved."
        case PhotoLibrary.AddError.noRoom: "There is not enough space on the iPhone."
        case CocoaError.fileWriteOutOfSpace: "There is not enough space on the iPhone."
        case is VolumeError: "The file could not be read from the drive."
        default: "iOS could not save it (\(Diagnostics.code(error)))."
        }
    }

    private func waitUntilActive() async {
        while UIApplication.shared.applicationState != .active { try? await Task.sleep(for: .milliseconds(300)) }
    }
}
