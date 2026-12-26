import SwiftUI

struct CopyReviewView: View {
    let review: CopyReview
    let onDeleted: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var folder: URL?
    @State private var matches: [CopyReview.Match] = []
    @State private var completed = 0
    @State private var checking = false
    @State private var deleting = false
    @State private var picking = false
    @State private var confirming = false
    @State private var failure: String?
    @State private var request = UUID()

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("Target", value: review.record.targetFolderPath)
                    LabeledContent("Last updated", value: review.record.finishedAt.formatted(date: .numeric, time: .standard))
                    LabeledContent("Verified copies", value: ByteCountText.string(fromBytes: review.record.performance?.verifiedBytes ?? 0))
                    if checking {
                        ProgressView(value: Double(completed), total: Double(review.assetIDs.count)) {
                            Text(verbatim: L10n.tr("Comparing originals and copies · %d/%d", completed, review.assetIDs.count))
                        }
                    } else if matches.isEmpty {
                        if let failure { Text(verbatim: failure).foregroundStyle(.secondary) }
                        Button(L10n.tr("Choose External Folder")) { picking = true }
                    } else {
                        Button(L10n.tr("Delete %d originals · %@", matches.count,
                                       ByteCountText.string(fromBytes: review.record.performance?.verifiedBytes ?? 0)),
                               role: .destructive) { confirming = true }
                            .disabled(deleting)
                    }
                } footer: {
                    Text("Only identical copies qualify. Deleting originals also affects devices syncing iCloud Photos.")
                }
                ForEach(matches, id: \.assetID) { match in
                    LabeledContent(match.filename, value: ByteCountText.string(fromBytes: match.bytes))
                        .font(.footnote)
                }
            }
            .navigationTitle(L10n.tr("Verify copies"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.tr("Cancel")) { dismiss() }.disabled(deleting)
                }
            }
            .interactiveDismissDisabled(deleting)
            .sheet(isPresented: $picking) {
                FolderPickerView { selected in
                    picking = false
                    folder = selected
                    request = UUID()
                } onCancel: {
                    picking = false
                }
            }
            .alert(L10n.tr("Delete Originals?"), isPresented: $confirming) {
                Button(L10n.tr("Delete"), role: .destructive) { deleteAfterConfirmation() }
                Button(L10n.tr("Cancel"), role: .cancel) {}
            } message: {
                Text(verbatim: L10n.tr("Move %d originals to Recently Deleted? The drive copies will be kept.", matches.count))
            }
            .task(id: request) { await checkCopies() }
            .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        }
    }

    @MainActor private func checkCopies() async {
        checking = true
        matches = []
        completed = 0
        failure = nil
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            UIApplication.shared.isIdleTimerDisabled = false
            checking = false
        }
        do {
            let selected = folder
            let target: URL?
            do {
                target = try await Task.detached {
                    try selected ?? ExternalStorageService().resolveSavedFolderURL()
                }.value
            } catch {
                throw CopyReview.ReviewError.unavailable
            }
            try Task.checkCancellation()
            guard let target else { throw CopyReview.ReviewError.unavailable }
            folder = target
            let checked = try await review.verify(folder: target) { count in
                await MainActor.run { completed = count }
            }
            try Task.checkCancellation()
            matches = checked
        } catch {
            failure = error.localizedDescription
        }
    }

    @MainActor private func deleteAfterConfirmation() {
        guard !deleting, let folder, !matches.isEmpty else { return }
        deleting = true
        Task {
            defer { deleting = false }
            do {
                try await review.deleteReviewedOriginals(matches, folder: folder)
                dismiss()
                onDeleted()
            } catch {
                matches = []
                failure = error.localizedDescription
            }
        }
    }
}
