import Foundation

enum VideoSortMode: String, CaseIterable, Identifiable {
    case dateDesc
    case dateAsc
    case sizeDesc
    case sizeAsc

    var id: String { rawValue }

    var displayText: String {
        switch self {
        case .dateDesc: L10n.tr("Date (Newest)")
        case .dateAsc: L10n.tr("Date (Oldest)")
        case .sizeDesc: L10n.tr("Size (Largest)")
        case .sizeAsc: L10n.tr("Size (Smallest)")
        }
    }

    /// Short label for the picker sort menu. Direction lives in the menu items.
    var pickerMenuLabel: String {
        switch self {
        case .dateDesc, .dateAsc:
            return L10n.tr("By date ▾")
        case .sizeDesc, .sizeAsc:
            return L10n.tr("By size ▾")
        }
    }
}

enum VideoSortField: String, CaseIterable, Identifiable {
    case date
    case size

    var id: String { rawValue }

    var displayText: String {
        switch self {
        case .date: L10n.tr("Date")
        case .size: L10n.tr("Size")
        }
    }
}

@MainActor
final class HomeViewModel: ObservableObject {
    @Published var permissionState: PhotoPermissionState = .notDetermined
    @Published var selectedFolderURL: URL?
    @Published var isFolderWritable = false
    @Published private(set) var isCheckingFolder = false
    @Published private(set) var deviceCapacity = VolumeCapacitySnapshot()
    @Published private(set) var driveCapacity = VolumeCapacitySnapshot()
    @Published var videos: [VideoAssetSummary] = []
    @Published var isScanningVideos = false
    @Published var alertMessage: String?

    // Sorting + size metadata (M9)
    @Published var sortMode: VideoSortMode = .dateDesc {
        didSet {
            applySort()
            if sortMode == .sizeAsc || sortMode == .sizeDesc {
                // To make size sorting deterministic, ensure sizes are prepared for the whole scan.
                Task { await prefetchSizesForAllScannedVideosIfNeeded() }
            }
        }
    }
    @Published private(set) var videoSizeBytesByID: [String: Int64] = [:]
    /// Estimated byte counts for iCloud-only videos (`PHAssetResource.fileSize`). Not used by Top-N.
    @Published private(set) var cloudEstimatesByID: [String: Int64] = [:]
    @Published private(set) var cloudOnlyAssetIDs: Set<String> = []
    @Published private(set) var isFetchingVideoSizes = false
    @Published private(set) var isFetchingAllVideoSizes = false

    // 1.0 rule selection
    @Published private(set) var monthSummaries: [MonthSummary] = []

    // List rendering controls (M10)
    @Published var listVisibleLimit: Int = 20
    @Published var showSelectedOnly: Bool = false {
        didSet {
            // Keep best-effort sizes visible as the visible set changes.
            prefetchSizesForVisibleRangeIfNeeded()
        }
    }

    /// Top 20 and month selection preselect videos. Year shortcuts only filter the grid.
    @Published var pickerFilter: PickerFilterChip = .all

    // M4: manual selection
    @Published var selectedVideoIDs: Set<String> = []
    @Published private(set) var selectedKnownSizeCount: Int = 0
    @Published private(set) var selectedTotalKnownBytes: Int64 = 0

    // M5: migration (minimal v1)
    @Published var isMigrating = false
    @Published var migrationProgress: MigrationProgress?
    @Published var lastMigrationResult: MigrationRunResult?
    @Published private(set) var latestAttempt: MigrationHistoryRecord?
    private var retryNumber = 0
    /// Latest finished batch, persisted so the home card survives relaunch. Nil until one copies something.
    @Published private(set) var lastMigrationSummary: LastMigrationSummary?
    /// Per-file copy + size-check state for the latest batch. Empty before the first run.
    @Published var copyItems: [CopyItemState] = []
    @Published var isMigrationSessionVisible = false
    /// When the current copy session began. Replaced on every start and re-copy.
    private var copySessionStartedAt: Date?

    // M7: deletion
    @Published var isDeleting = false
    @Published var isShowingDeleteConfirm = false
    /// Presented after originals move to Recently Deleted.
    @Published private(set) var deletionResultModel: DeletionResultViewModel?

    private(set) var hasLoadedInitialData = false
    private(set) var hasCompletedScan = false

    private let photoPermissionService: PhotoPermissionServicing
    private let externalStorageService: ExternalStorageServicing
    private let videoLibraryService: VideoLibraryServicing
    private let videoMigrationService: VideoMigrating
    private let photoDeletionService: PhotoDeleting
    private let selectionRulesService: SelectionRulesServicing
    private let volumeCapacityReader: VolumeCapacityReading
    /// App home lives on the data volume, so this URL's capacity is the device capacity.
    private let deviceVolumeURL: URL
    private let lastMigrationSummaryStore: LastMigrationSummaryStoring

    private var inFlightSizeAssetIDs: Set<String> = []
    private var monthIndex: [MonthKey: [String]] = [:]
    private var migrationTask: Task<Void, Never>?
    private var migrationGeneration = 0
    private var folderCheckGeneration = 0
    private let folderQueue = DispatchQueue(label: "com.wenfeng.clipdock.folder", qos: .userInitiated)
    private let now: @Sendable () -> Date
    private var pendingTopNSelection: Int?

    init(
        photoPermissionService: PhotoPermissionServicing = PhotoPermissionService(),
        externalStorageService: ExternalStorageServicing = ExternalStorageService(),
        videoLibraryService: VideoLibraryServicing = VideoLibraryService(),
        videoMigrationService: VideoMigrating = VideoMigrationService(),
        photoDeletionService: PhotoDeleting = PhotoDeletionService(),
        selectionRulesService: SelectionRulesServicing = SelectionRulesService(),
        now: @escaping @Sendable () -> Date = Date.init,
        volumeCapacityReader: VolumeCapacityReading = FileVolumeCapacityReader(),
        deviceVolumeURL: URL = URL(fileURLWithPath: NSHomeDirectory()),
        lastMigrationSummaryStore: LastMigrationSummaryStoring = LastMigrationSummaryStore()
    ) {
        self.photoPermissionService = photoPermissionService
        self.externalStorageService = externalStorageService
        self.videoLibraryService = videoLibraryService
        self.videoMigrationService = videoMigrationService
        self.photoDeletionService = photoDeletionService
        self.selectionRulesService = selectionRulesService
        self.now = now
        self.volumeCapacityReader = volumeCapacityReader
        self.deviceVolumeURL = deviceVolumeURL
        self.lastMigrationSummaryStore = lastMigrationSummaryStore
        self.lastMigrationSummary = lastMigrationSummaryStore.load()
    }

    @MainActor
    static func makeForCurrentEnvironment() -> HomeViewModel {
        return HomeViewModel()
    }

    func loadInitialDataIfNeeded() {
        guard !hasLoadedInitialData else { return }
        hasLoadedInitialData = true

        permissionState = photoPermissionService.currentStatus()
        refreshCapacitySnapshots()
        if selectedFolderURL == nil, !isCheckingFolder {
            checkFolder(nil, notify: false)
        }
        if permissionState == .notDetermined || permissionState.canReadLibrary {
            scanVideos()
        }
    }

    // MARK: - Home dashboard

    var librarySummary: HomeLibrarySummary {
        HomeLibrarySummary.make(
            videos: videos,
            sizesBytesByID: videoSizeBytesByID,
            rules: selectionRulesService
        )
    }

    var reclaimableSizeText: String {
        librarySummary.headlineText
    }

    var librarySublineText: String {
        librarySummary.sublineText
    }

    var storageBarFractions: StorageBarFractions {
        StorageBarFractions.make(
            videoBytes: librarySummary.reclaimableBytes,
            totalBytes: deviceCapacity.totalBytes,
            availableBytes: deviceCapacity.availableBytes
        )
    }

    var storageLegendText: String {
        StorageBarFractions.legend(
            availableBytes: deviceCapacity.availableBytes,
            totalBytes: deviceCapacity.totalBytes
        )
    }

    var capacityAvailableText: String {
        StorageBarFractions.byteText(deviceCapacity.availableBytes)
    }

    var capacityTotalText: String {
        StorageBarFractions.byteText(deviceCapacity.totalBytes)
    }

    var driveTitleText: String {
        let volumeName = selectedFolderURL == nil ? nil : driveCapacity.name
        return DriveStatusFormatter.title(volumeName: volumeName, folderURL: selectedFolderURL)
    }

    var driveStatusText: String {
        if isCheckingFolder { return L10n.tr("Checking folder…") }
        guard selectedFolderURL != nil else {
            return L10n.tr("Not Selected")
        }
        return DriveStatusFormatter.statusLine(
            isWritable: isFolderWritable,
            freeBytes: driveCapacity.availableBytes
        )
    }

    /// 「U 盘剩余 X GB」 for the picker tray. Nil when free space is unknown.
    var pickerDriveFreeText: String? {
        guard selectedFolderURL != nil else { return nil }
        return PickerTrayText.driveFreeText(freeBytes: driveCapacity.availableBytes)
    }

    var driveFolderPath: String? {
        selectedFolderURL?.path
    }

    func refreshCapacitySnapshots() {
        deviceCapacity = volumeCapacityReader.snapshot(at: deviceVolumeURL)
        if !isCheckingFolder, !isMigrating, let folder = selectedFolderURL {
            checkFolder(folder, notify: false)
        }
    }

    /// Preselects the largest videos using `SelectionRulesServicing.topNAssetIDsBySize`, replacing the current selection.
    func selectLargestVideos(count: Int = HomeLibrarySummary.defaultTopN) {
        guard count > 0 else { return }
        if count == HomeLibrarySummary.defaultTopN {
            pickerFilter = .top20
            if sortMode != .sizeDesc {
                sortMode = .sizeDesc
            }
        }
        if permissionState == .denied || permissionState == .restricted {
            scanVideos()
            return
        }
        if !permissionState.canReadLibrary {
            pendingTopNSelection = count
            scanVideos()
            return
        }
        if isScanningVideos || isFetchingAllVideoSizes || !hasCompletedScan {
            pendingTopNSelection = count
            if !isScanningVideos && !isFetchingAllVideoSizes {
                scanVideos()
            }
            return
        }
        applyLargestSelection(count: count)
    }

    func prepareManualPick() {
        pickerFilter = .all
        pendingTopNSelection = nil
        if permissionState == .denied || permissionState == .restricted {
            scanVideos()
            return
        }
        if !hasCompletedScan && !isScanningVideos && !isFetchingAllVideoSizes {
            scanVideos()
        }
    }

    /// Applies a picker chip. Top 20 reuses largest-video selection and shows the whole library.
    func selectPickerChip(_ chip: PickerFilterChip) {
        switch chip {
        case .top20:
            selectLargestVideos(count: HomeLibrarySummary.defaultTopN)
        case .months(let months):
            guard !months.isEmpty, permissionState.canReadLibrary else { return }
            pendingTopNSelection = nil
            pickerFilter = chip
            selectedVideoIDs = selectionRulesService.assetIDs(for: months, in: monthIndex)
            recomputeSelectedSizeTotals()
        case .year, .all:
            pickerFilter = chip
            pendingTopNSelection = nil
        }
    }

    /// Videos the picker grid should render for the active chip.
    /// Top 20 is largest-first unless the sort menu is on another mode.
    func pickerVisibleVideos(calendar: Calendar) -> [VideoAssetSummary] {
        if pickerFilter == .top20, sortMode != .sizeDesc {
            return videos
        }
        let sizes = pickerFilter == .top20 ? pickerOrderingSizes() : [:]
        return PickerFilterChip.visibleVideos(
            videos,
            chip: pickerFilter,
            calendar: calendar,
            sizesBytesByID: sizes
        )
    }

    func requestPhotoAccess() {
        Task {
            let status = await photoPermissionService.requestReadWriteAccess()
            permissionState = status
        }
    }

    func setSelectedFolder(_ folderURL: URL) {
        checkFolder(folderURL, save: true, notify: true)
    }

    func rescanFolderAccess() {
        checkFolder(selectedFolderURL, notify: true)
    }

    /// Bookmark resolution, write probes and statfs can all block on a disconnected drive.
    private func checkFolder(_ folder: URL?, save: Bool = false, notify: Bool) {
        folderCheckGeneration += 1
        let generation = folderCheckGeneration
        isCheckingFolder = true
        isFolderWritable = false
        driveCapacity = VolumeCapacitySnapshot()
        if save { selectedFolderURL = folder }
        let storage = externalStorageService
        let reader = volumeCapacityReader
        folderQueue.async { [weak self] in
            do {
                let url = try folder ?? storage.resolveSavedFolderURL()
                if save, let url { try storage.saveFolderBookmark(url) }
                let writable = url.map(storage.validateFolderWritable) ?? false
                let snapshot = url.map { target in
                    let started = target.startAccessingSecurityScopedResource()
                    defer { if started { target.stopAccessingSecurityScopedResource() } }
                    return reader.snapshot(at: target)
                } ?? VolumeCapacitySnapshot()
                Task { @MainActor [weak self] in
                    guard let self, self.folderCheckGeneration == generation else { return }
                    self.selectedFolderURL = url
                    self.driveCapacity = snapshot
                    self.isFolderWritable = writable
                    self.isCheckingFolder = false
                    if notify, !writable {
                        self.alertMessage = ExternalStorageError.folderNotWritable.errorDescription
                    }
                }
            } catch {
                Task { @MainActor [weak self] in
                    guard let self, self.folderCheckGeneration == generation else { return }
                    self.isCheckingFolder = false
                    self.selectedFolderURL = nil
                    self.alertMessage = save ? error.localizedDescription : ExternalStorageError.invalidBookmark.errorDescription
                }
            }
        }
    }

    func scanVideos() {
        guard !isScanningVideos else { return }

        if permissionState == .notDetermined {
            Task {
                let status = await photoPermissionService.requestReadWriteAccess()
                permissionState = status
                guard permissionState.canReadLibrary else {
                    alertMessage = L10n.tr("Photo access is required before scanning videos.")
                    pendingTopNSelection = nil
                    return
                }
                beginScan()
            }
            return
        }

        guard permissionState.canReadLibrary else {
            alertMessage = L10n.tr("Photo access is required before scanning videos.")
            return
        }

        beginScan()
    }

    private func beginScan() {
        isScanningVideos = true
        if case .months = pickerFilter { pickerFilter = .all }
        hasCompletedScan = false
        listVisibleLimit = 20
        showSelectedOnly = false
        selectedVideoIDs.removeAll()
        selectedKnownSizeCount = 0
        selectedTotalKnownBytes = 0
        lastMigrationResult = nil
        latestAttempt = nil
        copyItems = []
        copySessionStartedAt = nil
        isMigrationSessionVisible = false
        migrationGeneration += 1
        migrationTask?.cancel()
        migrationTask = nil
        videoSizeBytesByID = [:]
        cloudEstimatesByID = [:]
        cloudOnlyAssetIDs = []
        inFlightSizeAssetIDs = []
        monthSummaries = []
        monthIndex = [:]

        Task {
            let fetchedVideos = await videoLibraryService.fetchVideosSortedByDate(limit: nil)
            videos = fetchedVideos
            applySort()
            isScanningVideos = false
            rebuildMonthIndex()

            // Prepare sizes in the background so "Sort by Size" works immediately and correctly.
            await prefetchSizesForAllScannedVideosIfNeeded()
            hasCompletedScan = true
            if let pending = pendingTopNSelection {
                pendingTopNSelection = nil
                applyLargestSelection(count: pending)
            }
        }
    }

    private func applyLargestSelection(count: Int) {
        guard permissionState.canReadLibrary else { return }
        pendingTopNSelection = count
        Task {
            await prefetchSizesForAllScannedVideosIfNeeded()
            guard pendingTopNSelection == count else { return }
            pendingTopNSelection = nil
            let ids = selectionRulesService.topNAssetIDsBySize(
                n: count,
                videos: videos,
                sizesBytesByID: videoSizeBytesByID
            )
            selectedVideoIDs = Set(ids)
            recomputeSelectedSizeTotals()
            let knownCount = videos.filter { videoSizeBytesByID[$0.id] != nil }.count
            if ids.count < count && knownCount < videos.count {
                alertMessage = L10n.tr(
                    "Selected %d item(s). Some videos may not have a local size available (iCloud-only).",
                    ids.count
                )
            }
        }
    }

    // MARK: - Selection (M4)

    func toggleSelection(for assetID: String) {
        if selectedVideoIDs.contains(assetID) {
            selectedVideoIDs.remove(assetID)
            if let bytes = videoSizeBytesByID[assetID] {
                selectedTotalKnownBytes -= bytes
                selectedKnownSizeCount = max(0, selectedKnownSizeCount - 1)
            }
        } else {
            selectedVideoIDs.insert(assetID)
            if let bytes = videoSizeBytesByID[assetID] {
                selectedTotalKnownBytes += bytes
                selectedKnownSizeCount += 1
            }
        }
    }

    func selectAllScannedVideos() {
        selectedVideoIDs = Set(videos.map(\.id))
        recomputeSelectedSizeTotals()
    }

    func clearSelection() {
        selectedVideoIDs.removeAll()
        selectedKnownSizeCount = 0
        selectedTotalKnownBytes = 0
    }

    /// History only restores a selection. Each video must pass a fresh copy and verification.
    func selectUnfinished(_ record: MigrationHistoryRecord) -> Bool {
        guard !isMigrating, !isDeleting, permissionState.canReadLibrary, !isScanningVideos else {
            alertMessage = L10n.tr("Wait for the Photos scan and check library access.")
            return false
        }
        let wanted = record.unfinishedAssetIDs
        let available = wanted.intersection(videos.map(\.id))
        guard !available.isEmpty else {
            alertMessage = VideoMigrationError.assetNotFound.localizedDescription
            return false
        }
        pendingTopNSelection = nil
        pickerFilter = .all
        copyItems = []
        lastMigrationResult = nil
        latestAttempt = nil
        migrationGeneration += 1
        selectedVideoIDs = available
        recomputeSelectedSizeTotals()
        if available.count < wanted.count {
            alertMessage = L10n.tr("%d selected, %d no longer accessible in Photos.", available.count, wanted.count - available.count)
        }
        return true
    }

    // MARK: - Sorting + Size (M9)

    var sortField: VideoSortField {
        switch sortMode {
        case .dateDesc, .dateAsc:
            return .date
        case .sizeDesc, .sizeAsc:
            return .size
        }
    }

    var isSortAscending: Bool {
        switch sortMode {
        case .dateAsc, .sizeAsc:
            return true
        case .dateDesc, .sizeDesc:
            return false
        }
    }

    func setSort(field: VideoSortField) {
        let ascending = isSortAscending
        switch field {
        case .date:
            sortMode = ascending ? .dateAsc : .dateDesc
        case .size:
            sortMode = ascending ? .sizeAsc : .sizeDesc
        }
    }

    func toggleSortOrder() {
        switch sortMode {
        case .dateDesc:
            sortMode = .dateAsc
        case .dateAsc:
            sortMode = .dateDesc
        case .sizeDesc:
            sortMode = .sizeAsc
        case .sizeAsc:
            sortMode = .sizeDesc
        }
    }

    func formattedSizeText(for assetID: String) -> String {
        guard let bytes = videoSizeBytesByID[assetID] else { return "--" }
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB, .useTB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    func pickerCellContent(for video: VideoAssetSummary) -> VideoPickerCellContent {
        let exact = videoSizeBytesByID[video.id]
        let isCloudOnly = exact == nil && cloudOnlyAssetIDs.contains(video.id)
        return VideoPickerCellContent.make(
            durationSeconds: video.duration,
            exactByteCount: exact,
            estimateByteCount: isCloudOnly ? cloudEstimatesByID[video.id] : nil,
            isCloudOnly: isCloudOnly
        )
    }

    var pickerRunningTotal: VideoPickerRunningTotal {
        VideoPickerFormatting.runningTotal(selectedIDs: selectedVideoIDs, sizes: pickerItemSizes())
    }

    var selectedTotalSizeText: String {
        guard selectedKnownSizeCount > 0 else { return "--" }
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB, .useTB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: selectedTotalKnownBytes)
    }

    func ensureSizeLoaded(for assetID: String) {
        guard permissionState.canReadLibrary else { return }
        // Avoid duplicate per-row fetches when we are already prefetching sizes for the full library.
        guard !isFetchingAllVideoSizes else { return }
        guard videoSizeBytesByID[assetID] == nil else { return }
        guard !cloudOnlyAssetIDs.contains(assetID) else { return }
        guard !inFlightSizeAssetIDs.contains(assetID) else { return }
        inFlightSizeAssetIDs.insert(assetID)

        Task {
            let sizes = await videoLibraryService.fetchVideoFileSizesBytes(assetIDs: [assetID])
            if let bytes = sizes[assetID] {
                integrateExactSize(assetID: assetID, bytes: bytes)
            } else {
                await loadCloudEstimates(for: [assetID])
            }
            inFlightSizeAssetIDs.remove(assetID)

            // Only re-sort automatically when sorting by size to avoid annoying reorders.
            if sortMode != .dateDesc && sortMode != .dateAsc {
                applySort()
            }
        }
    }

    private func prefetchSizesForVisibleRangeIfNeeded() {
        guard permissionState.canReadLibrary else { return }
        let ids = Array(displayedVideos.map(\.id))
        guard !ids.isEmpty else { return }

        let missing = ids.filter {
            videoSizeBytesByID[$0] == nil
                && !cloudOnlyAssetIDs.contains($0)
                && !inFlightSizeAssetIDs.contains($0)
        }
        guard !missing.isEmpty else { return }

        isFetchingVideoSizes = true
        missing.forEach { inFlightSizeAssetIDs.insert($0) }
        Task {
            let sizes = await videoLibraryService.fetchVideoFileSizesBytes(assetIDs: missing)
            for (id, bytes) in sizes {
                integrateExactSize(assetID: id, bytes: bytes)
            }
            await loadCloudEstimates(for: missing)
            missing.forEach { inFlightSizeAssetIDs.remove($0) }
            isFetchingVideoSizes = false

            if sortMode != .dateDesc && sortMode != .dateAsc {
                applySort()
            }
        }
    }

    private func prefetchSizesForAllScannedVideosIfNeeded() async {
        guard permissionState.canReadLibrary else { return }
        guard !isFetchingAllVideoSizes else { return }
        let allIDs = videos.map(\.id)
        // Don't exclude in-flight IDs here. Full prefetch should attempt all unknown sizes at least once.
        let missing = allIDs.filter { videoSizeBytesByID[$0] == nil && !cloudOnlyAssetIDs.contains($0) }
        guard !missing.isEmpty else { return }

        isFetchingAllVideoSizes = true
        isFetchingVideoSizes = true
        let sizes = await videoLibraryService.fetchVideoFileSizesBytes(assetIDs: missing)
        for (id, bytes) in sizes {
            integrateExactSize(assetID: id, bytes: bytes)
        }
        await loadCloudEstimates(for: missing)
        isFetchingVideoSizes = false
        isFetchingAllVideoSizes = false

        if sortMode != .dateDesc && sortMode != .dateAsc {
            applySort()
        }
    }

    private func rebuildMonthIndex() {
        monthIndex = selectionRulesService.buildMonthIndex(videos: videos)
        monthSummaries = selectionRulesService.monthSummaries(from: monthIndex)
    }

    func applyMonthSelection(_ months: Set<MonthKey>) {
        let ids = selectionRulesService.assetIDs(for: months, in: monthIndex)
        addToSelection(ids)
    }

    func applyTopNSelection(_ n: Int) {
        guard n > 0 else { return }
        guard permissionState.canReadLibrary else {
            alertMessage = L10n.tr("Photo access is required before scanning videos.")
            return
        }

        Task {
            await prefetchSizesForAllScannedVideosIfNeeded()
            let ids = selectionRulesService.topNAssetIDsBySize(n: n, videos: videos, sizesBytesByID: videoSizeBytesByID)
            addToSelection(Set(ids))

            if ids.count < n {
                alertMessage = L10n.tr(
                    "Selected %d item(s). Some videos may not have a local size available (iCloud-only).",
                    ids.count
                )
            }
        }
    }

    func applyQuickFilter(months: Set<MonthKey>, topN: Int) {
        guard permissionState.canReadLibrary else {
            alertMessage = L10n.tr("Photo access is required before scanning videos.")
            return
        }

        Task {
            let candidates: [VideoAssetSummary]
            if months.isEmpty {
                candidates = videos
            } else {
                let ids = selectionRulesService.assetIDs(for: months, in: monthIndex)
                candidates = videos.filter { ids.contains($0.id) }
            }

            var selectedIDs: [String] = []
            if topN > 0 {
                await prefetchSizesForAllScannedVideosIfNeeded()
                selectedIDs = selectionRulesService.topNAssetIDsBySize(
                    n: topN,
                    videos: candidates,
                    sizesBytesByID: videoSizeBytesByID
                )
                if selectedIDs.count < topN {
                    alertMessage = L10n.tr(
                        "Selected %d item(s). Some videos may not have a local size available (iCloud-only).",
                        selectedIDs.count
                    )
                }
            } else {
                selectedIDs = candidates.map(\.id)
            }

            selectedVideoIDs = Set(selectedIDs)
            recomputeSelectedSizeTotals()
        }
    }

    private func applySort() {
        switch sortMode {
        case .dateDesc:
            videos.sort { $0.creationDate > $1.creationDate }
        case .dateAsc:
            videos.sort { $0.creationDate < $1.creationDate }
        case .sizeDesc:
            videos.sort { a, b in
                let sa = self.sortByteCount(for: a.id)
                let sb = self.sortByteCount(for: b.id)
                if let sa, let sb, sa != sb { return sa > sb }
                if sa != nil && sb == nil { return true }
                if sa == nil && sb != nil { return false }
                return a.creationDate > b.creationDate
            }
        case .sizeAsc:
            videos.sort { a, b in
                let sa = self.sortByteCount(for: a.id)
                let sb = self.sortByteCount(for: b.id)
                if let sa, let sb, sa != sb { return sa < sb }
                if sa != nil && sb == nil { return true }
                if sa == nil && sb != nil { return false }
                return a.creationDate > b.creationDate
            }
        }
    }

    // MARK: - List display (M10)

    var displayedVideos: [VideoAssetSummary] {
        let base = showSelectedOnly ? videos.filter { selectedVideoIDs.contains($0.id) } : videos
        let cap = min(base.count, listVisibleLimit)
        return Array(base.prefix(cap))
    }

    var hasMoreVideosToShow: Bool {
        let total = showSelectedOnly ? videos.filter { selectedVideoIDs.contains($0.id) }.count : videos.count
        return displayedVideos.count < total
    }

    func loadMoreVideos() {
        let total = showSelectedOnly ? videos.filter { selectedVideoIDs.contains($0.id) }.count : videos.count
        listVisibleLimit = min(listVisibleLimit + 20, total)
        prefetchSizesForVisibleRangeIfNeeded()
    }

    // MARK: - Migration (M5 minimal)

    func startMigration() {
        guard !isMigrating, !isDeleting else { return }
        guard permissionState.canReadLibrary else {
            alertMessage = L10n.tr("Photo access is required before migrating videos.")
            return
        }
        guard selectedFolderURL != nil else {
            alertMessage = VideoMigrationError.noTargetFolder.errorDescription
            return
        }
        guard isFolderWritable else {
            alertMessage = VideoMigrationError.targetFolderNotWritable.errorDescription
            return
        }
        // Preserve a stable order (current scan order: date desc).
        let selected = selectedVideoIDs
        let assetIDs = videos.filter { selected.contains($0.id) }.map(\.id)
        guard !assetIDs.isEmpty else {
            alertMessage = L10n.tr("Select at least one video to migrate.")
            return
        }

        copyItems = assetIDs.map { id in
            CopyItemState(
                assetID: id,
                displayName: id,
                expectedBytes: videoSizeBytesByID[id] ?? 0,
                status: .pending
            )
        }
        isMigrationSessionVisible = true
        lastMigrationResult = nil
        retryNumber = 0
        runMigration(assetIDs: assetIDs)
    }

    func recopyMismatchedFiles(assetIDs: [String]? = nil) {
        let requested = assetIDs.map { Set($0) }
        let ids = CopyDeletionPolicy.mismatchAssetIDs(in: copyItems)
        retryCopies(ids.filter { requested?.contains($0) ?? true })
    }

    func retryFailedFiles() {
        let ids = copyItems.compactMap { item -> String? in
            if case .failed = item.status { return item.assetID }
            return nil
        }
        retryCopies(ids)
    }

    private func retryCopies(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        guard !isMigrating, !isDeleting else { return }
        guard permissionState.canReadLibrary else {
            alertMessage = L10n.tr("Photo access is required before migrating videos.")
            return
        }
        guard selectedFolderURL != nil else {
            alertMessage = VideoMigrationError.noTargetFolder.errorDescription
            return
        }
        guard isFolderWritable else {
            alertMessage = VideoMigrationError.targetFolderNotWritable.errorDescription
            return
        }

        isMigrationSessionVisible = true
        let idSet = Set(ids)
        for index in copyItems.indices where idSet.contains(copyItems[index].assetID) {
            copyItems[index].status = .pending
            copyItems[index].actualBytes = nil
            copyItems[index].destinationURL = nil
        }
        retryNumber += 1
        runMigration(assetIDs: ids)
    }

    func stopMigration() {
        guard isMigrating else { return }
        migrationTask?.cancel()
        isMigrating = false
        for index in copyItems.indices {
            if case .copying = copyItems[index].status {
                copyItems[index].status = .pending
            }
        }
        rebuildLastMigrationResult()
    }

    func postponeOriginalDeletion() {
        guard !isMigrating, !isDeleting else { return }
        isMigrationSessionVisible = false
        // Leave only unfinished items selected for a subsequent copy or folder change.
        selectedVideoIDs = Set(copyItems.filter { !$0.status.isVerified }.map(\.assetID))
        recomputeSelectedSizeTotals()
    }

    var shouldShowMigrationSession: Bool {
        isMigrationSessionVisible || isMigrating
    }

    var copyEligibility: CopyDeletionEligibility {
        CopyDeletionPolicy.eligibility(for: copyItems)
    }

    var sessionStats: CopySessionStats {
        CopySessionStats.make(items: copyItems, isMigrating: isMigrating)
    }

    /// Byte progress while copying. Appends a remaining-time estimate once throughput is known.
    var copyingByteSubtitle: String {
        let stats = sessionStats
        let ratio = "\(ByteCountText.string(fromBytes: stats.copiedBytes)) / \(ByteCountText.string(fromBytes: stats.totalBytes))"
        guard let copySessionStartedAt else { return ratio }
        let elapsed = now().timeIntervalSince(copySessionStartedAt)
        guard let remaining = CopyTimeEstimator.remainingSeconds(
            copiedBytes: stats.copiedBytes,
            totalBytes: stats.totalBytes,
            elapsed: elapsed
        ) else {
            return ratio
        }
        return "\(ratio) · \(CopyTimeEstimator.minutesText(remaining))"
    }

    var deleteOriginalsButtonTitle: String {
        if lastMigrationResult?.destinationIssue != nil {
            return L10n.tr("Delete originals (available after verification)")
        }
        if !copyItems.isEmpty {
            let eligibility = copyEligibility
            // Stay on the unavailable label for the whole copy, including files already size-checked.
            if !isMigrating, eligibility.isVerificationComplete, eligibility.verifiedCount > 0 {
                return L10n.tr(
                    "Delete %d originals · %@",
                    eligibility.verifiedCount,
                    ByteCountText.string(fromBytes: eligibility.deletableBytes)
                )
            }
            return L10n.tr("Delete originals (available after verification)")
        }
        if let result = lastMigrationResult, result.successCount > 0 {
            return L10n.tr("Delete Originals")
        }
        return L10n.tr("Delete originals (available after verification)")
    }

    /// Footnote under a finished batch that still has size mismatches.
    var mismatchRetentionNote: String {
        let verified = copyEligibility.verifiedCount
        if copyEligibility.mismatchCount == 1 {
            return L10n.tr(
                "Only the %d verified items can be deleted. The mismatched one stays on the phone.",
                verified
            )
        }
        return L10n.tr(
            "Only the %d verified items can be deleted. Mismatched items stay on the phone.",
            verified
        )
    }

    private func runMigration(assetIDs requested: [String]) {
        guard let folderURL = selectedFolderURL else { return }
        guard !requested.isEmpty else { return }

        // Keep the selected order within each group and use the existing scan hints.
        let assetIDs = requested.filter { !cloudOnlyAssetIDs.contains($0) }
            + requested.filter(cloudOnlyAssetIDs.contains)
        let previous = migrationTask
        previous?.cancel()
        migrationGeneration += 1
        let generation = migrationGeneration
        let attemptNumber = retryNumber
        latestAttempt = nil
        copySessionStartedAt = now()
        isMigrating = true
        migrationProgress = MigrationProgress(
            completed: 0,
            total: max(copyItems.count, assetIDs.count),
            currentFilename: nil,
            isIndeterminate: true
        )

        migrationTask = Task { @MainActor [weak self] in
            // A stopped writer can still be cleaning up its last staging file.
            await previous?.value
            guard let self, !Task.isCancelled else { return }
            await self.videoMigrationService.migrateVideoAssetIDs(
                assetIDs, to: folderURL, retryNumber: attemptNumber
            ) { [weak self] progress in
                Task { @MainActor in
                    guard let self, self.migrationGeneration == generation, self.isMigrating else { return }
                    self.applyMigrationProgress(progress)
                }
            } onResult: { [weak self] result in
                Task { @MainActor in
                    guard let self, self.migrationGeneration == generation else { return }
                    self.latestAttempt = result.report
                    if self.isMigrating {
                        self.finishMigration(result, scopedAssetIDs: assetIDs)
                    }
                    if let reason = result.historySaveError {
                        let warning = L10n.tr("Could not save migration history. %@", reason)
                        self.alertMessage = [self.alertMessage, warning].compactMap { $0 }.joined(separator: "\n")
                    }
                }
            }
        }
    }

    private func applyMigrationProgress(_ progress: MigrationProgress) {
        migrationProgress = progress
        for file in progress.files {
            updateCopyItem(file.assetID) { item in
                if item.status.isFinished && !file.status.isFinished {
                    return
                }
                item.status = file.status
                if !file.displayName.isEmpty && file.displayName != file.assetID {
                    item.displayName = file.displayName
                }
                if file.expectedBytes > 0 {
                    item.expectedBytes = file.expectedBytes
                }
                if let actualBytes = file.actualBytes {
                    item.actualBytes = actualBytes
                }
                if let destinationURL = file.destinationURL {
                    item.destinationURL = destinationURL
                }
            }
        }
    }

    private func finishMigration(_ result: MigrationRunResult, scopedAssetIDs: [String]) {
        migrationGeneration += 1
        let allowed = Set(scopedAssetIDs)
        for success in result.successes where allowed.contains(success.assetID) {
            updateCopyItem(success.assetID) { item in
                item.status = .verified
                item.destinationURL = success.destinationURL
                item.actualBytes = success.bytes
                let source = success.sourceBytes ?? success.bytes
                if source > 0 {
                    item.expectedBytes = source
                }
                if item.displayName == item.assetID {
                    let name = success.destinationURL.lastPathComponent
                    if !name.isEmpty {
                        item.displayName = name
                    }
                }
            }
        }
        for mismatch in result.sizeMismatches where allowed.contains(mismatch.assetID) {
            updateCopyItem(mismatch.assetID) { item in
                item.status = .mismatch(expected: mismatch.expectedBytes, actual: mismatch.actualBytes)
                item.destinationURL = mismatch.destinationURL
                item.expectedBytes = mismatch.expectedBytes
                item.actualBytes = mismatch.fileWasMissing ? nil : mismatch.actualBytes
                if item.displayName == item.assetID {
                    let name = mismatch.destinationURL.lastPathComponent
                    if !name.isEmpty {
                        item.displayName = name
                    }
                }
            }
        }
        for failure in result.failures where allowed.contains(failure.assetID) {
            updateCopyItem(failure.assetID) { item in
                item.status = .failed(failure.message)
                if let name = failure.displayName { item.displayName = name }
            }
        }
        let pending = Set(result.pendingAssetIDs)
        for index in copyItems.indices where pending.contains(copyItems[index].assetID) {
            if !copyItems[index].status.isFinished {
                copyItems[index].status = .pending
            }
        }

        isMigrating = false
        migrationTask = nil
        rebuildLastMigrationResult()
        lastMigrationResult?.destinationIssue = result.destinationIssue
        lastMigrationResult?.pendingAssetIDs = result.pendingAssetIDs
        recordLastMigrationSummaryIfNeeded()

        if let issue = result.destinationIssue {
            folderCheckGeneration += 1
            isCheckingFolder = false
            isFolderWritable = false
            driveCapacity = VolumeCapacitySnapshot()
            alertMessage = issue
        } else if result.failureCount > 0, let batch = lastMigrationResult {
            alertMessage = L10n.tr(
                "Migration completed with failures: %d success, %d failed.",
                batch.successCount,
                batch.failureCount
            )
        }
    }

    private func rebuildLastMigrationResult() {
        var successes: [MigrationItemSuccess] = []
        var failures: [MigrationItemFailure] = []
        var mismatches: [MigrationSizeMismatch] = []
        successes.reserveCapacity(copyItems.count)

        for item in copyItems {
            switch item.status {
            case .verified:
                let bytes = item.actualBytes ?? item.expectedBytes
                let url = item.destinationURL ?? URL(fileURLWithPath: "/")
                successes.append(.init(assetID: item.assetID, destinationURL: url, bytes: bytes, sourceBytes: item.expectedBytes))
            case .mismatch(let expected, let actual):
                let url = item.destinationURL ?? URL(fileURLWithPath: "/")
                mismatches.append(.init(
                    assetID: item.assetID,
                    destinationURL: url,
                    expectedBytes: expected,
                    actualBytes: actual,
                    fileWasMissing: item.actualBytes == nil
                ))
            case .failed(let message):
                failures.append(.init(assetID: item.assetID, message: message, displayName: item.displayName))
            case .pending, .copying:
                break
            }
        }

        lastMigrationResult = MigrationRunResult(successes: successes, failures: failures, sizeMismatches: mismatches)
    }

    /// Writes the home-card summary once every file in the batch has a size-check outcome and at least one copied.
    private func recordLastMigrationSummaryIfNeeded() {
        let eligibility = copyEligibility
        guard eligibility.isVerificationComplete else { return }
        let copiedCount = eligibility.verifiedCount + eligibility.mismatchCount
        guard copiedCount > 0 else { return }
        let summary = LastMigrationSummary(
            date: now(),
            copiedCount: copiedCount,
            verifiedCount: eligibility.verifiedCount,
            totalCount: copyItems.count
        )
        lastMigrationSummary = summary
        lastMigrationSummaryStore.save(summary)
    }

    private func updateCopyItem(_ assetID: String, _ body: (inout CopyItemState) -> Void) {
        guard let index = copyItems.firstIndex(where: { $0.assetID == assetID }) else { return }
        body(&copyItems[index])
    }

    // MARK: - Deletion (M7)

    var deletableAssetIDs: [String] {
        guard lastMigrationResult?.destinationIssue == nil else { return [] }
        if !copyItems.isEmpty {
            return copyEligibility.deletableAssetIDs
        }
        return lastMigrationResult?.successes.map(\.assetID) ?? []
    }

    var deletableSuccessCount: Int {
        deletableAssetIDs.count
    }

    /// Delete stays off until every file in the batch has finished size verification, and at least one file matched.
    var isDeleteEnabled: Bool {
        if isDeleting || isMigrating || lastMigrationResult?.destinationIssue != nil { return false }
        if !copyItems.isEmpty {
            return copyEligibility.isDeleteEnabled
        }
        return (lastMigrationResult?.successCount ?? 0) > 0
    }

    func promptDeleteMigratedOriginals() {
        guard isDeleteEnabled else { return }
        isShowingDeleteConfirm = true
    }

    func deleteMigratedOriginals() {
        guard !isDeleting, !isMigrating, lastMigrationResult?.destinationIssue == nil else { return }
        guard permissionState.canDeleteFromLibrary else {
            alertMessage = L10n.tr("Full Photos access is required to delete videos.")
            return
        }

        let assetIDs: [String]
        let snapshot: DeletionResultSnapshot
        if !copyItems.isEmpty {
            let eligibility = copyEligibility
            guard eligibility.isDeleteEnabled else { return }
            let items = copyItems
            let successes = lastMigrationResult?.successes ?? []
            assetIDs = eligibility.deletableAssetIDs
            let copiedCount = eligibility.verifiedCount + eligibility.mismatchCount
            snapshot = DeletionResultSnapshot(
                copiedCount: copiedCount,
                verifiedMatchCount: eligibility.verifiedCount,
                verifiedTotalCount: copiedCount,
                pendingReleaseBytes: PendingReleaseTotal.releasedBytes(
                    deletableAssetIDs: assetIDs,
                    items: items,
                    successes: successes
                )
            )
        } else if let result = lastMigrationResult {
            assetIDs = result.successes.map(\.assetID)
            snapshot = DeletionResultSnapshot(deletedSuccesses: result.successes)
        } else {
            assetIDs = []
            snapshot = DeletionResultSnapshot(deletedSuccesses: [])
        }

        guard !assetIDs.isEmpty else {
            alertMessage = PhotoDeletionError.nothingToDelete.errorDescription
            return
        }

        isDeleting = true
        Task { @MainActor in
            do {
                try await photoDeletionService.deleteAssets(withLocalIDs: assetIDs)
                isDeleting = false
                deletionResultModel = DeletionResultViewModel.live(snapshot: snapshot)
                scanVideos()
            } catch {
                isDeleting = false
                alertMessage = error.localizedDescription
            }
        }
    }

    func dismissDeletionResult() {
        deletionResultModel?.cancelPendingRemeasure()
        deletionResultModel = nil
    }

    private func addToSelection(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        for id in ids where !selectedVideoIDs.contains(id) {
            selectedVideoIDs.insert(id)
            if let bytes = videoSizeBytesByID[id] {
                selectedTotalKnownBytes += bytes
                selectedKnownSizeCount += 1
            }
        }
    }

    /// Exact local bytes when known, otherwise the iCloud `fileSize` estimate.
    private func sortByteCount(for assetID: String) -> Int64? {
        if let exact = videoSizeBytesByID[assetID] {
            return exact
        }
        return cloudEstimatesByID[assetID]
    }

    /// Size map used to order the Top 20 grid. Same bytes as size sorting.
    private func pickerOrderingSizes() -> [String: Int64] {
        var sizes: [String: Int64] = [:]
        sizes.reserveCapacity(videos.count)
        for video in videos {
            if let bytes = sortByteCount(for: video.id) {
                sizes[video.id] = bytes
            }
        }
        return sizes
    }

    private func pickerItemSizes() -> [String: VideoPickerItemSize] {
        var sizes: [String: VideoPickerItemSize] = [:]
        sizes.reserveCapacity(videoSizeBytesByID.count + cloudOnlyAssetIDs.count)
        for (id, bytes) in videoSizeBytesByID {
            sizes[id] = VideoPickerItemSize(byteCount: bytes, isEstimate: false)
        }
        for id in cloudOnlyAssetIDs where sizes[id] == nil {
            sizes[id] = VideoPickerItemSize(byteCount: cloudEstimatesByID[id], isEstimate: true)
        }
        return sizes
    }

    private func integrateExactSize(assetID: String, bytes: Int64) {
        let wasMissing = videoSizeBytesByID[assetID] == nil
        videoSizeBytesByID[assetID] = bytes
        if cloudEstimatesByID[assetID] != nil {
            cloudEstimatesByID[assetID] = nil
        }
        if cloudOnlyAssetIDs.contains(assetID) {
            cloudOnlyAssetIDs.remove(assetID)
        }
        if wasMissing, selectedVideoIDs.contains(assetID) {
            selectedTotalKnownBytes += bytes
            selectedKnownSizeCount += 1
        }
    }

    private func loadCloudEstimates(for assetIDs: [String]) async {
        let unresolved = assetIDs.filter { videoSizeBytesByID[$0] == nil && !cloudOnlyAssetIDs.contains($0) }
        guard !unresolved.isEmpty else { return }
        let estimates = await videoLibraryService.fetchVideoCloudEstimates(assetIDs: unresolved)
        integrateCloudEstimates(estimates)
    }

    private func integrateCloudEstimates(_ incoming: [String: VideoCloudEstimate]) {
        guard !incoming.isEmpty else { return }
        var estimates = cloudEstimatesByID
        var cloudIDs = cloudOnlyAssetIDs
        var changed = false
        for (id, estimate) in incoming {
            guard videoSizeBytesByID[id] == nil else { continue }
            guard estimate.isCloudOnly else { continue }
            if !cloudIDs.contains(id) {
                cloudIDs.insert(id)
                changed = true
            }
            if let bytes = estimate.estimatedByteCount, bytes > 0, estimates[id] != bytes {
                estimates[id] = bytes
                changed = true
            }
        }
        guard changed else { return }
        cloudOnlyAssetIDs = cloudIDs
        cloudEstimatesByID = estimates
    }

    private func recomputeSelectedSizeTotals() {
        var total: Int64 = 0
        var known = 0
        for id in selectedVideoIDs {
            if let bytes = videoSizeBytesByID[id] {
                total += bytes
                known += 1
            }
        }
        selectedTotalKnownBytes = total
        selectedKnownSizeCount = known
    }
}
