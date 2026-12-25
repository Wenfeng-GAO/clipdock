import Foundation

enum PickerFilterChip: Hashable, Sendable {
    case top20
    case year(Int)
    case months(Set<MonthKey>)
    case all

    static func shortcuts(for summaries: [MonthSummary]) -> [Self] {
        let years = MonthSummaryGrouper.group(summaries).yearGroups
        return [.all, .top20] + years.map { .year($0.year) }
    }

    var selectedMonths: Set<MonthKey> {
        if case .months(let months) = self { return months }
        return []
    }

    var title: String {
        switch self {
        case .top20:
            return L10n.tr("Top 20")
        case .year(let year):
            return String(year)
        case .months(let months):
            if months.count == 1, let month = months.first { return month.displayText }
            return L10n.tr("%d months", months.count)
        case .all:
            return L10n.tr("All")
        }
    }

    static func visibleVideos(
        _ videos: [VideoAssetSummary],
        chip: PickerFilterChip,
        calendar: Calendar,
        sizesBytesByID: [String: Int64] = [:]
    ) -> [VideoAssetSummary] {
        switch chip {
        case .all:
            return videos
        case .year(let year):
            return videos.filter { $0.creationDate != .distantPast && calendar.component(.year, from: $0.creationDate) == year }
        case .months(let months):
            return videos.filter { months.contains(MonthKey(date: $0.creationDate, calendar: calendar)) }
        case .top20:
            return videos.sorted { lhs, rhs in
                let left = sizesBytesByID[lhs.id]
                let right = sizesBytesByID[rhs.id]
                if let left, let right, left != right {
                    return left > right
                }
                if left != nil && right == nil { return true }
                if left == nil && right != nil { return false }
                return lhs.creationDate > rhs.creationDate
            }
        }
    }
}

/// Bottom-tray copy of the drive card's free space. Nil hides the label.
enum PickerTrayText {
    static func driveFreeText(freeBytes: Int64?) -> String? {
        guard let freeBytes else { return nil }
        return L10n.tr("Drive free %@", ByteCountText.storage(freeBytes))
    }
}
