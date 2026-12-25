import SwiftUI

struct HistoryView: View {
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
                        HistoryDetailView(record: r)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(r.finishedAt, format: Date.FormatStyle(date: .numeric, time: .standard))
                                .font(.headline)
                            Text(verbatim: r.targetFolderPath)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Text(verbatim: "\(L10n.tr("Succeeded")): \(r.successes)  \(L10n.tr("Failed")): \(r.failures)")
                                .font(.subheadline)
                        }
                    }
                }
                Text("Up to 20 recent attempts with errors are stored on this iPhone.")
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

    var body: some View {
        List {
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
        .navigationTitle("Run Details")
        .toolbar {
            if record.failures > 0 {
                ShareLink(item: record.errorReport)
            }
        }
    }
}
