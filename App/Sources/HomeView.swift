import BackupCore
import Photos
import SwiftUI

/// Set once, in project.yml.
let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Photo Backup"

func size(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .file)) }

struct HomeView: View {
    @Environment(AppModel.self) private var model
    @State private var isChoosingYears = false
    @State private var isFreeingSpace = false
    @State private var isDimmed = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    if !isBackingUp {
                        if let deletion = model.deletion { DeletionCard(result: deletion) }
                        if let report = model.report { ReportCard(report: report) }
                    }
                    if !model.hasPhotoAccess {
                        photoAccess
                    } else if case .backingUp(let progress) = model.activity {
                        RunningCard(progress: progress, isDimmed: $isDimmed)
                    } else if model.drive == nil {
                        connect
                    } else {
                        ready
                    }
                }
                .padding()
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle(appName)
            .toolbar {
                NavigationLink { DiagnosticsView() } label: { Label("Diagnostics", systemImage: "stethoscope") }
            }
            .sheet(isPresented: $isChoosingYears) { YearPicker() }
            .sheet(isPresented: $isFreeingSpace, onDismiss: model.clearReview) { FreeSpaceView() }
            .toolbarVisibility(isDimmed && isBackingUp ? .hidden : .automatic, for: .tabBar)
        }
        .accessibilityHidden(isDimmed && isBackingUp)
        .overlay { if isDimmed, isBackingUp { DimScreen(isDimmed: $isDimmed) } }
        .onChange(of: isBackingUp) { isDimmed = false }
        .onChange(of: model.drive == nil) { _, gone in if gone { isChoosingYears = false; isFreeingSpace = false } }
    }

    private var isBackingUp: Bool {
        if case .backingUp = model.activity { true } else { false }
    }

    private var isScanning: Bool {
        if case .scanning = model.activity { true } else { false }
    }

    // MARK: Before a drive is ready

    private var photoAccess: some View {
        Card(icon: "photo.on.rectangle.angled", title: "Allow access to all photos") {
            Text(model.photoAccess == .limited
                 ? "You have shared only some photos, so a backup would miss the rest. Choose Full Access in Settings."
                 : "Keep your memories on a drive you own. The app copies every photo and video there. It has no internet features and sends nothing anywhere.")
            if model.photoAccess == .notDetermined {
                BigButton("Continue") { Task { await model.requestPhotoAccess() } }
            } else {
                BigButton("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
            }
        }
    }

    private var connect: some View {
        Card(icon: "externaldrive.badge.plus", title: "Plug in your drive") {
            if let problem = model.reviewError {
                Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            Text(DriveAccess.hasPickedBefore
                 ? "It is recognised automatically when iOS allows it. If nothing happens within a few seconds, choose the drive again."
                 : "Connect it to the USB-C port, then choose the drive or a folder on it. The app makes its own Photo Backup folder there and leaves everything else alone.")
            if model.activity == .opening { ProgressView() } else { BigButton("Choose Drive") { model.isPicking = true } }
        }
    }

    // MARK: Drive ready

    @ViewBuilder private var ready: some View {
        if let problem = model.scanError {
            Card(icon: "externaldrive.badge.exclamationmark", title: "Problem with the drive", tint: .orange) {
                Text(problem)
                BigButton("Try Again") { Task { await model.scanIfPossible() } }
            }
        } else if let plan = model.plan, !isScanning {
            planCard(plan)
            if !plan.alreadyBackedUp.isEmpty {
                Card(icon: "iphone.gen3", title: "Free up space on iPhone") {
                    Text("Remove photos that are safely on the drive. Favourites always stay.")
                    Button("Review What Can Be Removed") { model.clearReview(); isFreeingSpace = true }
                        .buttonStyle(.bordered).controlSize(.large)
                        .accessibilityIdentifier("freeSpace")
                        .disabled(model.isBusy)
                }
            }
        } else {
            Card(icon: "magnifyingglass", title: "Looking for new photos") {
                if case .scanning(let progress?) = model.activity {
                    ProgressView(value: progress.fraction)
                    Text("\(progress.done) of \(progress.total)").foregroundStyle(.secondary).monospacedDigit()
                } else {
                    ProgressView()
                }
            }
        }
        if model.plan != nil {
            Button("Check Again") { Task { await model.scanIfPossible() } }.disabled(model.isBusy)
        }
        Button("Use Another Drive") { model.isPicking = true }.disabled(model.isBusy && !isScanning)
    }

    @ViewBuilder private func planCard(_ plan: BackupPlan) -> some View {
        let verdict = plan.verdict(for: .everything)
        let about = plan.isEstimate ? "about " : ""
        let known = plan.alreadyBackedUp.count
        if plan.new.isEmpty {
            Card(icon: "checkmark.circle.fill", title: known == 0 ? "Nothing new to back up" : "Everything is backed up", tint: .green) {
                if known > 0 {
                    Text("\(known == 1 ? "1 item on this iPhone is" : "\(known) items on this iPhone are") also on \(model.drive?.name ?? "the drive").")
                        .accessibilityIdentifier("allBackedUp")
                }
                Text("The backup holds \(items(model.itemsOnDrive)) in total.").foregroundStyle(.secondary)
                incompleteNote(plan)
            }
        } else {
            Card(icon: "externaldrive.fill", title: plan.new.count == 1 ? "1 new item" : "\(plan.new.count) new items") {
                Text("Needs \(about)\(size(plan.newBytes)). \(plan.freeBytes.map { "The drive has \(size($0)) free." } ?? "")")
                switch verdict {
                case .tooLarge(let missing):
                    Label("This backup is too large for the drive by \(about)\(size(missing)).", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    BigButton("Choose Years") { isChoosingYears = true }
                    let count = plan.countFitting(bytes: plan.fittingBytes)
                    if count > 0 {
                        Button("Back Up What Fits (about \(items(count)))") {
                            model.backUp(.oldestFitting(bytes: plan.fittingBytes))
                        }
                        .buttonStyle(.bordered).controlSize(.large)
                    }
                    Button("Try Everything Anyway") { model.backUp(.everything) }
                    Text("You can also use a larger drive. Photos kept only in iCloud are counted here but cannot be copied, so the real need may be smaller.")
                        .font(.footnote).foregroundStyle(.secondary)
                default:
                    if verdict == .tight {
                        Label("It might not fit. If the drive fills up, the backup stops and keeps what was copied.",
                              systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    }
                    BigButton("Back Up Now") { model.backUp(.everything) }
                    if plan.years.filter({ $0.new > 0 }).count > 1 {
                        Button("Choose Years") { isChoosingYears = true }
                    }
                }
                if plan.isEstimate, plan.new.contains(where: { $0.summary.kind == .video }) {
                    Text("Sizes are estimates. ProRes videos can need much more space.").font(.footnote).foregroundStyle(.secondary)
                }
                let away = plan.new.count { model.onlyInICloud.contains($0.summary.id) }
                if away > 0 {
                    Text("\(away) of these were only in iCloud last time, so they may not be copied.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                incompleteNote(plan)
            }
            .disabled(model.isBusy)
        }
    }
}

@MainActor @ViewBuilder private func incompleteNote(_ plan: BackupPlan) -> some View {
    if !plan.incomplete.isEmpty {
        Text("Photos is missing part of \(items(plan.incomplete.count)), such as the video of a Live Photo. What exists was copied. Anything with a missing part stays on the iPhone.")
            .font(.footnote).foregroundStyle(.secondary)
    }
}

struct YearPicker: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: Set<Int> = []

    var body: some View {
        NavigationStack {
            List(model.plan?.years.filter { $0.new > 0 } ?? []) { year in
                Button {
                    if chosen.remove(year.year) == nil { chosen.insert(year.year) }
                } label: {
                    HStack {
                        Image(systemName: chosen.contains(year.year) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(.tint)
                        VStack(alignment: .leading) {
                            Text(yearName(year.year)).font(.headline)
                            Text("\(year.new) new, \(size(year.newBytes))").foregroundStyle(.secondary)
                        }
                        Spacer()
                        if case .tooLarge = model.plan?.verdict(bytes: year.newBytes) {
                            Text("Too large").font(.footnote).foregroundStyle(.orange)
                        }
                    }
                }
                .foregroundStyle(.primary)
                .accessibilityAddTraits(chosen.contains(year.year) ? .isSelected : [])
            }
            .navigationTitle("Choose Years")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .safeAreaInset(edge: .bottom) {
                if let plan = model.plan, !chosen.isEmpty {
                    let bytes = plan.selection(.years(chosen)).reduce(Int64(0)) { $0 + $1.bytes }
                    VStack(spacing: 8) {
                        if case .tooLarge(let missing) = plan.verdict(bytes: bytes) {
                            Text("Too large by \(size(missing))").foregroundStyle(.orange)
                        }
                        BigButton("Back Up \(size(bytes))") { model.backUp(.years(chosen)); dismiss() }
                            .disabled(model.isBusy)
                    }
                    .padding().background(.bar)
                }
            }
        }
    }
}

func yearName(_ year: Int) -> String { year == 0 ? "Unknown date" : String(year) }

private struct RunningCard: View {
    @Environment(AppModel.self) private var model
    let progress: BackupProgress
    @Binding var isDimmed: Bool

    var body: some View {
        Card(icon: "arrow.right.circle", title: "Backing up") {
            ProgressView(value: progress.fraction)
            Text("\(progress.done) of \(items(progress.total))").monospacedDigit().foregroundStyle(.secondary)
            switch model.background {
            case .waiting: Text("Keep the app open for a moment.")
            case .granted: Text("You can use other apps now. For a long backup, it is safest to leave this screen open.")
            case .unavailable: Text("Keep this screen open. iOS is not letting this backup run in the background.")
            }
            Text("Keep the drive plugged in. For a long backup, start with a full battery, or charge wirelessly or through a USB-C hub with power.")
                .font(.footnote).foregroundStyle(.secondary)
            Button("Dim Screen") { isDimmed = true }.buttonStyle(.bordered).controlSize(.large)
            Button("Stop", role: .destructive) { model.stopWork() }
        }
    }
}

/// A black screen for long backups. The app stays in front, which is the most reliable way to finish.
private struct DimScreen: View {
    @Environment(AppModel.self) private var model
    @Binding var isDimmed: Bool

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if case .backingUp(let progress) = model.activity {
                VStack(spacing: 8) {
                    Text(progress.fraction.formatted(.percent.precision(.fractionLength(0)))).font(.largeTitle).monospacedDigit()
                    Text("Tap to return. Do not lock the iPhone.")
                }
                .foregroundStyle(.white.opacity(0.35))
            }
        }
        .contentShape(.rect)
        .onTapGesture { isDimmed = false }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
    }
}

private struct ReportCard: View {
    @Environment(AppModel.self) private var model
    let report: BackupReport

    private var hasGaps: Bool { !report.failures.isEmpty || !report.notOnPhone.isEmpty || report.incomplete > 0 }

    private var title: String {
        switch report.stop {
        case nil: hasGaps ? "Backup finished, with gaps" : "Backup complete"
        case .reachedLimit: "Backed up what fits"
        case .stoppedByUser: "Backup paused"
        case .driveFull: "The drive is full"
        case .driveDisconnected: "The drive was disconnected"
        case .driveTrouble: "The drive is not working properly"
        case .photosNotResponding: "Photos stopped responding"
        }
    }

    var body: some View {
        let good = report.stop == nil && !hasGaps
        Card(icon: good ? "checkmark.seal.fill" : "exclamationmark.circle", title: title, tint: good ? .green : .orange) {
            if report.copied > 0 {
                Text("\(report.copied) copied and verified, \(size(report.copiedBytes)).").accessibilityIdentifier("copied")
            } else if report.recognized == 0 {
                Text("Nothing was copied.").accessibilityIdentifier("copied")
            }
            if report.stop == .stoppedByUser, model.pausedInBackground {
                Text("iOS ended it while the app was in the background. Start the backup again to continue.")
            }
            if report.stop == .photosNotResponding { Text("Close the app completely and open it again, or restart the iPhone. Then start the backup again.") }
            if report.recognized > 0 { Text(report.recognized == 1 ? "1 was already on the drive." : "\(report.recognized) were already on the drive.") }
            if report.remaining > 0 {
                Text(report.stop == .reachedLimit ? "\(report.remaining) did not fit." : "\(report.remaining) left. The next backup continues from here.")
            }
            if !report.notOnPhone.isEmpty {
                Text("\(report.notOnPhone.count) have their originals only in iCloud, so they were not backed up. To include them, open Settings, tap your name, then iCloud > Photos, choose Download and Keep Originals and wait. The iPhone needs room for all of them. If it has too little, download them on a computer instead.")
            }
            if !report.failures.isEmpty {
                DisclosureGroup("\(report.failures.count) could not be copied") {
                    ForEach(Dictionary(grouping: report.failures, by: \.reason).sorted { $0.value.count > $1.value.count }, id: \.key) {
                        Text("\($0.value.count): \($0.key)\n\(dates($0.value))").frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            if report.incomplete > 0 { Text("For \(report.incomplete), Photos is missing part of the item. What exists was copied.") }
            if report.stop != .driveDisconnected, !model.isBusy { Text("It is safe to unplug the drive now.") }
            Text("Photos in a locked Hidden album are not included. iOS hides them from apps.")
                .font(.footnote).foregroundStyle(.secondary)
            Button("Done") { model.dismissReport() }
        }
    }

    /// When the photos were taken, so that they can be found in Photos.
    private func dates(_ failures: [BackupReport.Failure]) -> String {
        let shown = failures.prefix(20).map { $0.date?.formatted(date: .abbreviated, time: .shortened) ?? "no date" }
        return shown.joined(separator: "\n") + (failures.count > 20 ? "\nand \(failures.count - 20) more" : "")
    }
}

// MARK: Building blocks

func items(_ count: Int) -> String { count == 1 ? "1 item" : "\(count) items" }

struct Card<Content: View>: View {
    let icon: String
    let title: String
    var tint: Color = .accentColor
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 40)).foregroundStyle(tint).accessibilityHidden(true)
            Text(title).font(.title2.bold())
            content
        }
        .multilineTextAlignment(.center)
        .padding(20)
        .frame(maxWidth: .infinity)
        .background(.fill.quaternary, in: .rect(cornerRadius: 24))
    }
}

struct BigButton: View {
    let title: String
    let action: () -> Void

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) { Text(title).font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6) }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
    }
}
