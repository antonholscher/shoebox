import BackupCore
import SwiftUI

struct FreeSpaceView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    /// nil means every year.
    @State private var year: Int?
    @State private var understands = false

    var body: some View {
        NavigationStack {
            Form {
                switch model.activity {
                case .checking(let progress): checking(progress)
                case .deleting(let done, let total):
                    Section { ProgressView(value: Double(done), total: Double(max(1, total))) } footer: {
                        Text("Confirm in the message from iOS.")
                    }
                default:
                    if let review = model.review { result(review) } else { choose }
                }
            }
            .navigationTitle("Free Up Space")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { if case .checking = model.activity { model.stopWork() }; dismiss() }
                }
            }
        }
        .interactiveDismissDisabled(model.isBusy)
        .onChange(of: model.deletion) { _, new in if new != nil { dismiss() } }
    }

    @ViewBuilder private var choose: some View {
        Section {
            Picker("Photos from", selection: $year) {
                Text("All years").tag(Int?.none)
                ForEach(model.plan?.years ?? []) { Text(yearName($0.year)).tag(Int?.some($0.year)) }
            }
        } footer: {
            Text("Every copy is read back from the drive in full first, which takes about as long as copying it. For the strictest check, unplug the drive and plug it in again before you start.")
        }
        Section {
            Button("Check Photos") { Task { await model.reviewDeletion(years: year.map { [$0] }) } }
                .disabled(model.isBusy)
        }
    }

    @ViewBuilder private func checking(_ progress: BackupProgress?) -> some View {
        Section {
            ProgressView(value: progress?.fraction ?? 0)
            if let progress { Text("\(progress.done) of \(progress.total)").monospacedDigit() }
            Button("Stop", role: .destructive) { model.stopWork() }
        } header: { Text("Checking copies on the drive") }
    }

    @ViewBuilder private func result(_ review: DeletionReview) -> some View {
        Section {
            LabeledContent("Photos from", value: model.reviewedYears.map { $0.map(yearName).joined(separator: ", ") } ?? "All years")
            LabeledContent("Can be removed", value: "\(review.ready.count)")
            LabeledContent("Space", value: size(review.readyBytes))
            Button("Choose Other Photos") { understands = false; model.clearReview() }
        }
        if !review.kept.isEmpty {
            Section("Stays on iPhone") {
                ForEach(KeepReason.allCases.filter { review.kept[$0] != nil }, id: \.self) {
                    LabeledContent($0.text, value: "\(review.kept[$0] ?? 0)")
                }
            }
        }
        if !review.ready.isEmpty {
            Section {
                Toggle("I understand", isOn: $understands).accessibilityIdentifier("understand")
            } header: { Text("Before you continue") } footer: {
                Text("""
                • The drive will hold your only copy. If it is lost or breaks, the photos are gone. A second drive is a good idea.
                • If iCloud Photos is on, the photos disappear from all your devices.
                • If you use a Shared Library, they disappear for everyone in it.
                • If your iCloud storage is over its limit, iOS may erase them at once, with no way back.
                """)
            }
            Section {
                Button("Remove \(review.ready.count) from iPhone", role: .destructive) { Task { await model.deleteReviewed() } }
                    .disabled(!understands || model.isBusy || model.deletionBlocked)
                    .accessibilityIdentifier("remove")
            } footer: {
                let prompts = (review.ready.count + AppModel.deletionBatch - 1) / AppModel.deletionBatch
                Text(model.deletionBlocked ? "Close the app completely and open it again first."
                     : prompts == 1 ? "iOS asks you to confirm once." : "iOS asks you to confirm \(prompts) times, once per \(AppModel.deletionBatch) photos.")
            }
        }
    }
}

struct DeletionCard: View {
    @Environment(AppModel.self) private var model
    let result: AppModel.DeletionResult

    var body: some View {
        Card(icon: "trash", title: result.removed == 0 ? "Nothing was removed" : "\(result.removed) moved to Recently Deleted") {
            if let message = result.message { Text(message) }
            if result.removed > 0 {
                Text("One step left to get back \(size(result.bytes)):").font(.headline)
                Text("In Photos, open Collections, then Recently Deleted. Tap Select, then Delete All.")
                Text("This also erases anything else in Recently Deleted. If you skip it, iOS erases them after about 30 days.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Button("Done") { model.dismissDeletion() }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("deletionResult")
    }
}

extension KeepReason {
    var text: String {
        switch self {
        case .favorite: "Favourites"
        case .notBackedUp: "Not backed up yet"
        case .changedSinceBackup: "Changed since backup"
        case .incomplete: "Files missing in Photos"
        case .unreadable: "Could not be read"
        case .missingFromDrive: "Copy missing from drive"
        case .damagedOnDrive: "Copy on drive is damaged"
        case .noRoomForDetails: "No room on drive for new details"
        case .raw: "RAW photos (remove in Photos)"
        case .partOfKeptBurst: "Part of a burst being kept"
        case .protectedByPhotos: "iOS does not allow removal"
        }
    }
}
