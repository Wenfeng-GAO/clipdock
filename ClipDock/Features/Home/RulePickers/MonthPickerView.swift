import SwiftUI

struct MonthPickerView: View {
    let summaries: [MonthSummary]
    let instructions: String
    let onApply: (Set<MonthKey>) -> Void
    let onDone: () -> Void

    @State private var selection: Set<MonthKey>

    init(
        summaries: [MonthSummary],
        initialSelection: Set<MonthKey> = [],
        instructions: String = L10n.tr("Applying replaces your selection with all videos from these months."),
        onApply: @escaping (Set<MonthKey>) -> Void,
        onDone: @escaping () -> Void
    ) {
        self.summaries = summaries
        self.instructions = instructions
        self.onApply = onApply
        self.onDone = onDone
        _selection = State(initialValue: initialSelection)
    }

    var body: some View {
        let grouped = MonthSummaryGrouper.group(summaries)
        let count = summaries.filter { selection.contains($0.key) }.reduce(0) { $0 + $1.count }
        NavigationStack {
            List {
                Text(instructions)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                ForEach(grouped.yearGroups) { group in
                    let keys = Set(group.months.map(\.key))
                    let allSelected = keys.isSubset(of: selection)
                    Section {
                        ForEach(group.months) { month in
                            monthRow(month)
                        }
                    } header: {
                        HStack {
                            Text(verbatim: "\(group.year) · \(group.totalCount)")
                            Spacer()
                            Button(allSelected ? L10n.tr("Clear") : L10n.tr("Select All")) {
                                if allSelected {
                                    selection.subtract(keys)
                                } else {
                                    selection.formUnion(keys)
                                }
                            }
                        }
                    }
                }
                if let unknown = grouped.unknown {
                    Section { monthRow(unknown) }
                }
            }
            .navigationTitle(L10n.tr("Select by Month"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.tr("Cancel")) {
                        onDone()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.tr("Select %d", count)) {
                        onApply(selection)
                        onDone()
                    }
                    .disabled(count == 0)
                }
            }
        }
    }

    private func monthRow(_ month: MonthSummary) -> some View {
        let isSelected = selection.contains(month.key)
        return Button {
            if isSelected {
                selection.remove(month.key)
            } else {
                selection.insert(month.key)
            }
        } label: {
            HStack {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                Text(month.key.displayText)
                Spacer()
                Text(L10n.tr("%d videos", month.count))
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
