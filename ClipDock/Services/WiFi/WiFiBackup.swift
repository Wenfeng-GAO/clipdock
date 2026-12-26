import BackgroundTasks
import Network
import UIKit

/// The main actor owns the queue and all user actions. PhotoKit reads and
/// disk staging run outside it. URLSession owns the uploads after resume().
@MainActor
final class WiFiBackup: ObservableObject {
    static let shared = WiFiBackup()
    static let processingID = "com.wenfeng.clipdock.wifi"

    @Published private(set) var state = WiFiLedger()
    @Published private(set) var pair: WiFiPair?
    @Published private(set) var wifi = false
    @Published private(set) var powered = false
    @Published private(set) var preparing = false
    @Published private(set) var connecting = false
    @Published private(set) var freeSpace: Int64?
    @Published private(set) var problem: String?
    @Published private(set) var backgroundWarning: String?
    @Published private(set) var usbActive = false

    private let storage = WiFiStorage()
    private var session: URLSession?
    private var monitor: NWPathMonitor?
    private var batteryObserver: NSObjectProtocol?
    private var worker: Task<Void, Never>?
    private var original: WiFiOriginal?
    private var restoring = false
    private var skipped: Set<String> = []
    private var completions: [String: () -> Void] = [:]
    private var foregroundTimer: Timer?
    private var handoff: UIBackgroundTaskIdentifier = .invalid
    private var generation = 0

    private init() {}

    var busy: Bool { preparing || !state.tickets.isEmpty }
    var enabled: Bool { pair != nil && (state.automatic || state.manual) && !state.paused }
    private var mayRun: Bool {
        pair != nil && !restoring && !connecting &&
            state.mayRun(wifi: wifi, powered: powered, usbActive: usbActive)
    }

    func restore() {
        guard pair == nil else { return }
        do {
            guard let saved = try WiFiKeychain.load() else { return }
            try storage.prepare()
            let ledger = try storage.load()
            guard ledger.library == saved.library else { throw WiFiFailure.storage }
            state = ledger
            pair = saved
            restoring = true
            monitorConditions()
            let transport = WiFiTransport(pair: saved)
            let background = transport.backgroundSession(id: ledger.sessionID)
            session = background
            Task {
                let tasks = await background.allTasks
                guard session === background else { return }
                let live = Set(tasks.compactMap(\.taskDescription))
                for task in tasks {
                    guard let key = task.taskDescription, state.tickets[key] != nil, enabled,
                          state.manual || powered else {
                        task.cancel()
                        if let key = task.taskDescription { state.tickets.removeValue(forKey: key) }
                        continue
                    }
                    if task.state == .suspended { task.resume() }
                }
                // Missing tasks are retried from the last acknowledged part.
                state.tickets = state.tickets.filter { live.contains($0.key) }
                restoring = false
                do {
                    try storage.prune(keeping: live)
                    try persist()
                } catch {
                    fail(error)
                    return
                }
                schedule()
                kick()
            }
        } catch {
            problem = WiFiFailure.message(error)
        }
    }

    func monitorConditions() {
        guard monitor == nil else { return }
        UIDevice.current.isBatteryMonitoringEnabled = true
        powerChanged()
        batteryObserver = NotificationCenter.default.addObserver(
            forName: UIDevice.batteryStateDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.powerChanged() }
        }
        #if targetEnvironment(simulator)
        let path = NWPathMonitor()
        #else
        let path = NWPathMonitor(requiredInterfaceType: .wifi)
        #endif
        monitor = path
        path.pathUpdateHandler = { [weak self] value in
            let available = value.status == .satisfied && !value.isExpensive && !value.isConstrained
            Task { @MainActor in
                guard let self else { return }
                self.wifi = available
                self.conditionsChanged()
            }
        }
        path.start(queue: DispatchQueue(label: "com.wenfeng.clipdock.wifi.path"))
    }

    private func powerChanged() {
        let battery = UIDevice.current.batteryState
        let wasPowered = powered
        powered = battery == .charging || battery == .full
        conditionsChanged(forceScan: powered && !wasPowered)
    }

    func foreground(_ active: Bool) {
        foregroundTimer?.invalidate()
        foregroundTimer = nil
        guard active, pair != nil else {
            protectHandoff()
            return
        }
        endHandoff()
        powerChanged()
        foregroundTimer = Timer.scheduledTimer(withTimeInterval: 90, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.kick() }
        }
    }

    func setUSBActive(_ active: Bool) {
        usbActive = active
        conditionsChanged()
    }

    private func conditionsChanged(forceScan: Bool = false) {
        if mayRun {
            kick(forceScan: forceScan)
        } else if enabled && !restoring {
            interrupt()
        }
    }

    func connect(code: String) async {
        guard !connecting, !busy, !restoring else { return }
        connecting = true
        defer {
            connecting = false
            kick()
        }
        do {
            let incoming = try WiFiPair.parse(code)
            guard pair == nil || incoming.library == state.library else { throw WiFiFailure.differentFolder }
            let status = try await WiFiTransport(pair: incoming).probe()
            try Task.checkCancellation()
            try storage.prepare()
            var updated = incoming.library == state.library ? state : WiFiLedger()
            updated.library = status.library
            updated.folder = status.folder
            updated.sessionID = WiFiTransport.prefix + UUID().uuidString
            updated.lastError = nil
            updated.retryAfter = nil
            try storage.save(updated)
            do {
                try WiFiKeychain.save(incoming)
            } catch {
                try storage.save(state)
                throw error
            }
            session?.invalidateAndCancel()
            state = updated
            pair = incoming
            session = WiFiTransport(pair: incoming).backgroundSession(id: updated.sessionID)
            freeSpace = status.available
            problem = nil
            skipped = []
            monitorConditions()
            foreground(true)
            schedule()
        } catch {
            problem = WiFiFailure.message(error)
        }
    }

    func disconnect() {
        interrupt()
        session?.invalidateAndCancel()
        session = nil
        restoring = false
        foreground(false)
        do {
            try WiFiKeychain.remove()
            pair = nil
            state = WiFiLedger()
            problem = nil
            freeSpace = nil
            skipped = []
            try storage.prepare()
            try persist()
            try storage.prune(keeping: [])
        } catch {
            problem = WiFiFailure.message(error)
        }
        schedule()
    }

    func configure(automatic: Bool? = nil, includeExisting: Bool? = nil, allowCloud: Bool? = nil) {
        guard pair != nil else { return }
        if let includeExisting { state.includeExisting = includeExisting }
        if let allowCloud { state.allowCloud = allowCloud }
        if let automatic {
            state.automatic = automatic
            if automatic { state.paused = false }
            if !automatic && !state.manual { interrupt() }
        }
        state.lastScan = nil
        state.retryAfter = nil
        skipped = []
        saveOrPause()
        schedule()
        kick()
    }

    func pause() {
        state.paused = true
        interrupt()
        saveOrPause()
        schedule()
    }

    func clearPending() {
        pause()
        state.pending = []
        state.partial = [:]
        state.manual = false
        state.batch = nil
        state.lastError = nil
        skipped = []
        saveOrPause()
    }

    /// Explicit batches can run on battery. Never expand a month selection
    /// into the whole library on a retry.
    func startNow(ids: [String]? = nil) {
        guard pair != nil, !connecting, !restoring, !usbActive else { return }
        if let ids {
            guard state.pending.isEmpty, !ids.isEmpty else { return }
            state.enqueue(ids, manually: true)
        } else {
            state.manual = true
            if state.pending.isEmpty { state.lastScan = nil }
        }
        state.paused = false
        state.retryAfter = nil
        skipped = []
        problem = nil
        state.lastError = nil
        saveOrPause()
        schedule()
        kick()
    }

    private func interrupt() {
        generation += 1
        worker?.cancel()
        worker = nil
        original = nil
        preparing = false
        endHandoff()
        let cancelled = Set(state.tickets.keys)
        state.tickets = [:]
        if let session, !cancelled.isEmpty {
            session.getAllTasks { tasks in
                for task in tasks where cancelled.contains(task.taskDescription ?? "") { task.cancel() }
            }
            saveOrPause()
        }
    }

    func schedule() {
        backgroundWarning = nil
        guard enabled else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.processingID)
            return
        }
        let request = BGProcessingTaskRequest(identifier: Self.processingID)
        request.requiresExternalPower = true
        request.requiresNetworkConnectivity = true
        request.earliestBeginDate = state.retryAfter
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            backgroundWarning = L10n.tr("Background scheduling unavailable. Check Background App Refresh.")
        }
    }

    func backgroundPass() async {
        schedule()
        guard enabled else { return }
        powerChanged()
        // A cold launch needs the initial path update and session reconciliation.
        for _ in 0..<30 where !wifi || restoring {
            if Task.isCancelled { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard !Task.isCancelled, powered else { return }
        kick(forceScan: true)
        await worker?.value
    }

    func expire() {
        // URLSession can keep transferring files already handed to the system.
        worker?.cancel()
        original = nil
        endHandoff()
    }

    /// Use the processing window for subsequent refills when more than one
    /// window of files is queued. The daemon can finish the last window alone.
    func processWhileCharging() async -> Bool {
        await backgroundPass()
        while mayRun && powered && !Task.isCancelled {
            if let worker {
                await worker.value
            } else if !state.tickets.isEmpty && state.nextPart(excluding: skipped) != nil {
                do { try await Task.sleep(for: .seconds(2)) }
                catch { return false }
            } else {
                break
            }
        }
        return !Task.isCancelled && state.lastError == nil && problem == nil
    }

    /// Finish preparing the current window when the user locks the screen.
    /// On expiration only durable URLSession uploads continue.
    private func protectHandoff() {
        guard worker != nil, handoff == .invalid else { return }
        handoff = UIApplication.shared.beginBackgroundTask(withName: "ClipDock Wi-Fi queue") { [weak self] in
            Task { @MainActor in self?.expire() }
        }
    }

    private func endHandoff() {
        guard handoff != .invalid else { return }
        UIApplication.shared.endBackgroundTask(handoff)
        handoff = .invalid
    }

    func registerEvents(for id: String, completion: @escaping () -> Void) {
        if pair == nil { restore() }
        guard state.sessionID == id, session != nil else { completion(); return }
        completions[id] = completion
    }

    func finishedEvents(for id: String) {
        guard let completion = completions.removeValue(forKey: id) else { return }
        if id == state.sessionID {
            kick()
            protectHandoff()
        }
        completion()
    }

    private func kick(forceScan: Bool = false) {
        guard mayRun, worker == nil, let pair, let session else { return }
        if let retryAfter = state.retryAfter {
            guard retryAfter <= Date() else { return }
            state.retryAfter = nil
            skipped = []
        }
        let due = state.lastScan.map { Date().timeIntervalSince($0) > 900 } ?? true
        // Failed or cloud-only originals must not prevent later nightly scans.
        let scan = (state.pending.isEmpty || (!state.manual && state.tickets.isEmpty)) && (forceScan || due)
        guard scan || state.nextPart(excluding: skipped) != nil else { return }
        let revision = generation
        preparing = true
        worker = Task {
            defer {
                if generation == revision {
                    preparing = false
                    worker = nil
                    endHandoff()
                    deferSkippedIfIdle()
                }
            }
            do {
                guard PhotoPermissionService().currentStatus().canReadLibrary else {
                    throw WiFiFailure.permission
                }
                if scan {
                    let ids = await WiFiOriginal.discover(since: state.includeExisting ? nil : state.since)
                    try Task.checkCancellation()
                    state.enqueue(ids, manually: state.manual)
                    try persist()
                }
                guard !state.pending.isEmpty else { return }
                if state.tickets.isEmpty {
                    let status = try await WiFiTransport(pair: pair).probe()
                    try Task.checkCancellation()
                    freeSpace = status.available
                    state.folder = status.folder
                    if skipped.isEmpty { state.lastError = nil }
                    if status.available == 0 { throw WiFiFailure.server(507) }
                }
                try await fillWindow(pair: pair, session: session)
            } catch {
                if !Task.isCancelled, revision == generation { fail(error) }
            }
        }
    }

    private func fillWindow(pair: WiFiPair, session: URLSession) async throws {
        // Bounded disk use on the phone. Multiple jobs per wake reduce the
        // background session's relaunch rate limiter on long overnight runs.
        while mayRun, state.tickets.count < 16,
              let next = state.nextPart(excluding: skipped) {
            try Task.checkCancellation()
            let part: WiFiPart
            do {
                if original?.video.assetID != next.assetID {
                    original = nil
                    let prepared = try await WiFiOriginal.open(id: next.assetID, allowCloud: state.allowCloud, storage: storage)
                    try Task.checkCancellation()
                    original = prepared
                }
                guard let original else { throw WiFiFailure.unavailable }
                part = try await original.stage(next.index, in: storage)
            } catch {
                try Task.checkCancellation()
                if case WiFiFailure.phoneFull = error {
                    if !state.tickets.isEmpty { return }
                    throw error
                }
                skipped.insert(next.assetID)
                let name = original?.video.assetID == next.assetID ? original?.displayName : nil
                original = nil
                state.recordFailure([name, WiFiFailure.message(error)].compactMap { $0 }.joined(separator: " · "))
                try persist()
                continue
            }
            let file = storage.partURL(part.id)
            do {
                try Task.checkCancellation()
                let request = try part.request(for: pair)
                try state.track(part)
                try persist()
                let task = session.uploadTask(with: request, fromFile: file)
                task.taskDescription = part.id.uuidString
                task.countOfBytesClientExpectsToSend = part.video.size(of: part.index)
                task.resume()
                if part.index + 1 == part.video.partCount { original = nil }
            } catch {
                state.tickets.removeValue(forKey: part.id.uuidString)
                VideoMigrationService.removeTemporaryFile(file)
                throw error
            }
        }
    }

    private func deferSkippedIfIdle() {
        if worker == nil, !skipped.isEmpty, state.tickets.isEmpty,
           state.nextPart(excluding: skipped) == nil {
            state.manual = false
            state.retryAfter = Date().addingTimeInterval(1800)
            saveOrPause()
            schedule()
        }
    }

    func finished(key: String, sessionID: String, response: HTTPURLResponse?, error: Error?) {
        guard let id = UUID(uuidString: key) else { return }
        VideoMigrationService.removeTemporaryFile(storage.partURL(id))
        guard sessionID == state.sessionID, let pair, let ticket = state.tickets[key] else { return }
        do {
            if let error { throw error }
            let published = try ticket.receipt(response, for: pair)
            try state.acknowledge(key, published: published)
            if state.verified[ticket.video.assetID] != nil && original?.video.assetID == ticket.video.assetID {
                original = nil
            }
            try persist()
            if state.pending.isEmpty { schedule() }
            deferSkippedIfIdle()
            kick()
        } catch {
            state.tickets.removeValue(forKey: key)
            if case WiFiFailure.server(422) = error {
                state.partial.removeValue(forKey: ticket.video.assetID)
            }
            fail(error)
        }
    }

    private func persist() throws {
        try storage.save(state)
    }

    private func saveOrPause() {
        do { try persist() }
        catch {
            state.paused = true
            problem = WiFiFailure.message(error)
        }
    }

    private func fail(_ error: Error) {
        interrupt()
        state.recordFailure(WiFiFailure.message(error))
        state.retryAfter = Date().addingTimeInterval(300)
        saveOrPause()
        schedule()
    }
}
