import SwiftUI

struct HistoryView: View {
    let onReview: (CopyReview) -> Void
    let onSelectUnfinished: (MigrationHistoryRecord) -> Void
    @State private var records: [MigrationHistoryRecord]?
    @State private var loadError: String?

    var body: some View {
        List {
            if let loadError {
                Text(verbatim: L10n.tr("Could not read migration history. %@", loadError))
            } else if let records {
                if records.isEmpty {
                    Text("No history yet.")
                        .foregroundStyle(.secondary)
                }
                ForEach(records) { r in
                    NavigationLink {
                        HistoryDetailView(
                            record: r, onSelectUnfinished: onSelectUnfinished,
                            review: CopyReview(record: r, history: records), onReview: onReview
                        )
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(r.finishedAt, format: Date.FormatStyle(date: .numeric, time: .standard))
                                .font(.headline)
                            if let performance = r.performance {
                                Text(verbatim: "\(performance.attemptLabel) · \(performance.durationText) · \(performance.effectiveSpeedText)")
                                    .font(.subheadline.monospacedDigit())
                            }
                            Text(verbatim: r.targetFolderPath)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Text(verbatim: "\(L10n.tr("Succeeded")): \(r.successes)  \(L10n.tr("Failed")): \(r.failures)")
                                .font(.subheadline)
                        }
                    }
                }
                Text("This iPhone keeps the last 20 attempts with errors and the last 20 without errors.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
        }
        .navigationTitle("History")
        .task {
            do {
                records = try await Task.detached {
                    try MigrationHistoryStore().load()
                }.value
            } catch {
                loadError = error.localizedDescription
            }
        }
    }
}

struct HistoryDetailView: View {
    let record: MigrationHistoryRecord
    var onSelectUnfinished: ((MigrationHistoryRecord) -> Void)? = nil
    var review: CopyReview?
    var onReview: ((CopyReview) -> Void)?

    var body: some View {
        List {
            if record.destinationIssue != nil || record.pendingAssetIDs != nil {
                Section {
                    if let issue = record.destinationIssue { Text(verbatim: issue) }
                    if let pending = record.pendingAssetIDs {
                        Text(verbatim: L10n.tr("%d videos not started", pending.count))
                    }
                }
            }
            if let onSelectUnfinished, !record.unfinishedAssetIDs.isEmpty {
                Button(L10n.tr("Select %d unfinished videos", record.unfinishedAssetIDs.count)) {
                    onSelectUnfinished(record)
                }
            }
            if let review, let onReview {
                Button(L10n.tr("Recheck %d copies", review.assetIDs.count)) { onReview(review) }
            }
            if let performance = record.performance {
                Section {
                    LabeledContent("Success rate of processed files", value: record.successRateText)
                    ForEach(performance.metrics) { row in
                        LabeledContent(row.label, value: row.value)
                    }
                } header: {
                    Text(verbatim: performance.attemptLabel)
                } footer: {
                    Text("Effective speed counts verified bytes over elapsed time. Copy phase speed counts measured bytes over time spent copying.")
                }
                if !performance.stages.isEmpty {
                    Section {
                        ForEach(performance.stages) { row in
                            LabeledContent(row.label, value: row.value)
                        }
                    } header: {
                        Text("Time by stage")
                    } footer: {
                        if performance.wallSeconds != nil {
                            Text("Stage percentages use cumulative work time. Parallel tasks overlap.")
                        }
                        Text("iCloud time includes the entire Photos request when download progress was reported.")
                    }
                }
            }
            Section("Summary") {
                LabeledContent("Last updated", value: record.finishedAt.formatted(date: .numeric, time: .standard))
                if let version = record.appVersion {
                    LabeledContent("App Version", value: version)
                }
                if let requested = record.requestedCount {
                    LabeledContent("Selected Videos", value: "\(requested)")
                }
                LabeledContent("Target", value: record.targetFolderPath)
                LabeledContent("Succeeded", value: "\(record.successes)")
                LabeledContent("Failed", value: "\(record.failures)")
            }

            if !record.items.isEmpty {
                itemSection
            }
        }
        .navigationTitle(record.performance == nil ? L10n.tr("Run Details") : L10n.tr("Performance report"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if record.failures > 0 || record.performance != nil {
                ShareLink(item: record.errorReport)
            }
        }
    }

    private var itemSection: some View {
        Section(record.requestedCount == nil ? L10n.tr("Items") : L10n.tr("Failures")) {
            ForEach(record.items, id: \.self) { item in
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: item.displayName ?? item.assetID)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Text(verbatim: item.status == .success ? L10n.tr("Succeeded") : L10n.tr("Failed"))
                        .font(.caption)
                        .foregroundStyle(item.status == .success ? .green : .red)
                    if let path = item.destinationRelativePath {
                        Text(path)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    if let msg = item.errorMessage {
                        Text(verbatim: msg)
                            .font(.caption)
                            .textSelection(.enabled)
                    }
                }
            }
        }
    }
}
