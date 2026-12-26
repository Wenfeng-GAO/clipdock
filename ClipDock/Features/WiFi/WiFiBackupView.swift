import SwiftUI

private let wifiTint = Color(red: 0.40, green: 0.86, blue: 0.82)

private extension WiFiBackup {
    var statusText: String {
        if connecting { return L10n.tr("Connecting to Mac…") }
        guard pair != nil else { return L10n.tr("Pair with your Mac") }
        if state.paused { return L10n.tr("Backup paused") }
        if usbActive { return L10n.tr("Waiting for USB copy") }
        if problem != nil || state.lastError != nil { return L10n.tr("Check backup details") }
        if !wifi { return L10n.tr("Waiting for Wi-Fi") }
        if !state.tickets.isEmpty { return L10n.tr("Sending to Mac") }
        if preparing { return L10n.tr("Preparing videos…") }
        if state.lastScan != nil && state.pending.isEmpty && !state.automatic { return L10n.tr("Backup up to date") }
        if state.automatic && !powered { return L10n.tr("Waiting for power") }
        if !state.pending.isEmpty { return L10n.tr("Ready to resume") }
        if state.automatic { return L10n.tr("Automatic backup on") }
        return L10n.tr("Paired")
    }
}

struct WiFiBackupCard: View {
    @ObservedObject private var backup = WiFiBackup.shared
    let show: () -> Void

    var body: some View {
        Button(action: show) {
            HStack(spacing: 12) {
                Image(systemName: "wifi").foregroundStyle(wifiTint).font(.system(size: 19, weight: .medium))
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.tr("Wi-Fi Backup")).font(.system(size: 15)).foregroundStyle(.white)
                    Text(backup.statusText).font(.system(size: 13)).foregroundStyle(.secondary)
                }
                Spacer()
                if backup.busy { ProgressView() }
                Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.secondary)
            }
            .padding(14)
            .background(Color(red: 0.078, green: 0.086, blue: 0.102), in: RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("wifi.backup")
    }
}

struct WiFiBackupView: View {
    @ObservedObject var home: HomeViewModel
    @ObservedObject private var backup = WiFiBackup.shared
    @Environment(\.dismiss) private var dismiss
    @State private var scanning = false
    @State private var choosingMonths = false
    @State private var unpairing = false
    @State private var clearing = false
    @State private var selectedMonths: Set<MonthKey> = []
    @State private var confirmMonths = false

    private var state: WiFiLedger { backup.state }

    var body: some View {
        NavigationStack {
            List {
                if let pair = backup.pair {
                    receiver(pair)
                    if let reason = backup.problem ?? state.lastError {
                        warning(reason)
                    }
                    actions
                    options
                    if let warningText = backup.backgroundWarning { warning(warningText) }
                    details
                } else {
                    pairing
                    if let reason = backup.problem { warning(reason) }
                }
            }
            .navigationTitle(L10n.tr("Wi-Fi Backup"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.tr("Done")) { dismiss() }
                }
            }
            .task { backup.monitorConditions() }
            .sheet(isPresented: $scanning) {
                PairingScanner { code in
                    scanning = false
                    Task { await backup.connect(code: code) }
                }
            }
            .sheet(isPresented: $choosingMonths, onDismiss: {
                if !selectedMonths.isEmpty { confirmMonths = true }
            }) {
                MonthPickerView(
                    summaries: home.monthSummaries,
                    instructions: L10n.tr("Select months to back up to your Mac."),
                    onApply: { selectedMonths = $0 },
                    onDone: { choosingMonths = false }
                )
            }
            .confirmationDialog(L10n.tr("Back up selected months?"), isPresented: $confirmMonths, titleVisibility: .visible) {
                Button(L10n.tr("Back up to Mac")) {
                    let rules = SelectionRulesService()
                    let ids = rules.assetIDs(for: selectedMonths, in: rules.buildMonthIndex(videos: home.videos))
                    backup.startNow(ids: home.videos.map(\.id).filter(ids.contains))
                }
            }
            .confirmationDialog(L10n.tr("Remove this pairing and local backup history?"), isPresented: $unpairing,
                                titleVisibility: .visible) {
                Button(L10n.tr("Unpair Mac"), role: .destructive) { backup.disconnect() }
            }
            .confirmationDialog(L10n.tr("Clear pending transfers and pause backup?"), isPresented: $clearing,
                                titleVisibility: .visible) {
                Button(L10n.tr("Clear queue"), role: .destructive) { backup.clearPending() }
            }
        }
        .tint(wifiTint)
        .preferredColorScheme(.dark)
    }

    private var pairing: some View {
        Group {
            Section {
                VStack(alignment: .leading, spacing: 16) {
                    Image(systemName: "laptopcomputer.and.iphone").font(.system(size: 42)).foregroundStyle(wifiTint)
                    Text(L10n.tr("Back up to your Mac")).font(.title2.weight(.semibold))
                    Text(L10n.tr("Open ClipDock Receiver on your Mac, choose a folder on the drive and start receiving. Keep both devices on the same network."))
                        .font(.subheadline).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button { scanning = true } label: {
                        Label(L10n.tr("Scan Mac pairing code"), systemImage: "qrcode.viewfinder")
                            .frame(maxWidth: .infinity)
                            .foregroundStyle(.black)
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                }.padding(.vertical, 12)
            }
            Section {
                HStack {
                    Text(L10n.tr("Pairing key"))
                    Spacer()
                    if backup.connecting { ProgressView() }
                    PasteButton(payloadType: String.self) { values in
                        guard let code = values.first else { return }
                        Task { await backup.connect(code: code) }
                    }
                }
            } footer: {
                Text(L10n.tr("You can also copy the pairing key on your Mac and paste it here. Originals stay in Photos."))
            }
        }
        .disabled(backup.connecting)
    }

    private func receiver(_ pair: WiFiPair) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    Image(systemName: "desktopcomputer").foregroundStyle(wifiTint).font(.title)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: pair.host).font(.headline)
                        Text(verbatim: state.folder).font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if backup.busy { ProgressView() }
                }
                Divider()
                HStack {
                    Text(backup.statusText).font(.subheadline.weight(.medium))
                    Spacer()
                    if !state.pending.isEmpty {
                        Text(verbatim: L10n.tr("%d pending", state.pending.count))
                            .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                Text(verbatim: L10n.tr("%d backed up · %@", state.verified.count, ByteCountText.string(fromBytes: state.verifiedBytes)))
                    .font(.title3.weight(.semibold)).monospacedDigit()
                if let batch = state.batch {
                    if !state.pending.isEmpty {
                        ProgressView(value: Double(batch.completed), total: Double(batch.count))
                            .accessibilityLabel(L10n.tr("Wi-Fi Backup"))
                    }
                    HStack {
                        Text(verbatim: L10n.tr("Latest batch · %d/%d", batch.completed, batch.count))
                        Spacer()
                        if batch.rate > 0 {
                            Text(verbatim: L10n.tr("%.2f MB/s", batch.rate))
                        }
                    }
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                if !state.tickets.isEmpty {
                    Text(verbatim: L10n.tr("Queued with iOS · %@", ByteCountText.string(fromBytes: state.queuedBytes)))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let free = backup.freeSpace, free >= 0 {
                    Text(verbatim: L10n.tr("Mac space at last check · %@", ByteCountText.string(fromBytes: free)))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 8)
        }
    }

    private var actions: some View {
        Section {
            if backup.busy || (state.manual && !state.paused && state.lastError == nil) {
                Button(L10n.tr("Pause backup")) { backup.pause() }
            } else {
                Button(state.pending.isEmpty ? L10n.tr("Back up now") : L10n.tr("Resume backup")) {
                    backup.startNow()
                }
                .disabled(!backup.wifi || backup.usbActive)
                if state.pending.isEmpty {
                    Button(L10n.tr("Back up by month")) {
                        selectedMonths = []
                        choosingMonths = true
                    }
                    .disabled(home.monthSummaries.isEmpty || backup.usbActive)
                }
            }
            if !state.pending.isEmpty {
                Button(L10n.tr("Clear queue"), role: .destructive) { clearing = true }
            }
        } footer: {
            Text(L10n.tr("Manual backup works on battery. Wi-Fi backup keeps your originals in Photos."))
        }
    }

    private var options: some View {
        Section {
            Toggle(L10n.tr("Back up while charging"), isOn: Binding(
                get: { state.automatic }, set: { backup.configure(automatic: $0) }
            ))
            Picker(L10n.tr("Backup scope"), selection: Binding(
                get: { state.includeExisting }, set: { backup.configure(includeExisting: $0) }
            )) {
                Text(L10n.tr("New since pairing")).tag(false)
                Text(L10n.tr("All accessible videos")).tag(true)
            }
            .disabled(!state.pending.isEmpty || backup.busy)
            Toggle(L10n.tr("Download originals from iCloud"), isOn: Binding(
                get: { state.allowCloud }, set: { backup.configure(allowCloud: $0) }
            ))
            .disabled(backup.busy)
        } footer: {
            Text(L10n.tr("iOS schedules background work while charging on Wi-Fi. Keep the Mac receiver open. For a charger trigger, use Start charging backup in Shortcuts."))
        }
    }

    private var details: some View {
        Section {
            if let date = state.lastBackup {
                LabeledContent(L10n.tr("Last Wi-Fi backup"), value: date.formatted(date: .abbreviated, time: .shortened))
            }
            if let date = state.lastScan {
                LabeledContent(L10n.tr("Last scan"), value: date.formatted(date: .abbreviated, time: .shortened))
            }
            if !state.issues.isEmpty {
                NavigationLink(L10n.tr("Backup errors")) {
                    List(state.issues) { event in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(event.date, format: .dateTime.month().day().hour().minute())
                                .font(.caption).foregroundStyle(.secondary)
                            Text(verbatim: event.message).textSelection(.enabled)
                        }
                    }
                    .navigationTitle(L10n.tr("Backup errors"))
                }
            }
            Button(L10n.tr("Refresh pairing code")) { scanning = true }
                .disabled(backup.busy || backup.connecting)
            Button(L10n.tr("Unpair Mac"), role: .destructive) { unpairing = true }
                .disabled(backup.connecting)
        }
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.subheadline)
    }
}
