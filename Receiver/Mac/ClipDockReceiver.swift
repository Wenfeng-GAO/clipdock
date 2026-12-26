import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI
import SystemConfiguration

private func label(_ en: String, _ zh: String) -> String {
    Locale.preferredLanguages.first?.hasPrefix("zh") == true ? zh : en
}

@MainActor
final class Receiver: ObservableObject {
    @Published var folder = UserDefaults.standard.url(forKey: "destination")
    @Published var running = false
    @Published var starting = false
    @Published var pairing = false
    @Published private(set) var available: Int64 = -1
    @Published private(set) var count = 0
    @Published private(set) var bytes: Int64 = 0
    @Published private(set) var message: String?
    @Published private(set) var code: String?
    private var process: Process?
    private var input: FileHandle?
    private var activity: NSObjectProtocol?

    func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = label("Use this folder", "选择接收目录")
        if panel.runModal() == .OK, let selected = panel.url {
            folder = selected.resolvingSymlinksInPath()
            UserDefaults.standard.set(folder, forKey: "destination")
            available = -1
            message = nil
        }
    }

    func start(rotate: Bool = false) {
        guard process == nil, let folder,
              let host = SCDynamicStoreCopyLocalHostName(nil) as String?,
              let helper = Bundle.main.url(forAuxiliaryExecutable: "ClipDockServer") else {
            message = label("Check the destination and Mac local hostname.", "请检查目标目录和 Mac 的本地主机名。")
            return
        }

        let state = URL.applicationSupportDirectory.appendingPathComponent("ClipDock Receiver")
        let config: [String: Any] = [
            "Folder": folder.path, "State": state.path, "Host": host.lowercased() + ".local", "Port": 48237, "Rotate": rotate
        ]
        let worker = Process()
        let output = Pipe()
        let control = Pipe()
        worker.executableURL = helper
        worker.standardOutput = output
        worker.standardInput = control
        worker.standardError = FileHandle.nullDevice
        message = nil
        starting = true
        count = 0
        bytes = 0
        do {
            let line = try JSONSerialization.data(withJSONObject: config) + Data([10])
            try worker.run()
            process = worker
            input = control.fileHandleForWriting
            try input?.write(contentsOf: line)
        } catch {
            message = error.localizedDescription
            stop()
            return
        }

        Task { [weak self] in
            do {
                for try await line in output.fileHandleForReading.bytes.lines {
                    guard let self, self.process === worker else { return }
                    try self.apply(line)
                }
            } catch {
                guard self?.process === worker else { return }
                self?.message = error.localizedDescription
            }
            guard self?.process === worker else { return }
            if self?.message == nil {
                self?.message = label("Receiver stopped. Start it again.", "接收服务已退出，请重新启动。")
            }
            self?.stop()
        }
    }

    private func apply(_ line: String) throws {
        guard let event = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return }
        if let free = event["available"] as? Int64 { available = free }
        switch event["kind"] as? String {
        case "ready":
            guard let payload = event["pairing"] as? [String: Any] else { throw CocoaError(.fileReadCorruptFile) }
            code = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
            running = true
            starting = false
            pairing = true
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled, .userInitiated], reason: "Receive ClipDock videos"
            )
        case "received":
            if event["published"] as? Bool == true {
                count += 1
                bytes += event["bytes"] as? Int64 ?? 0
            }
            message = nil
            pairing = false
        case "error":
            switch event["status"] as? Int {
            case 409:
                message = running ? label("File conflict. Original kept.", "目标文件冲突，已保留原文件。")
                    : label("Port 48237 is busy.", "端口 48237 已被占用。")
            case 507: message = label("The destination is full.", "接收盘空间不足。")
            case 422: message = label("Verification failed. Retry on iPhone.", "校验失败，请在 iPhone 上重试。")
            case 503: message = label("Check the drive and restart receiving.", "请检查接收盘和目录权限，再重新开始接收。")
            default: message = label("Transfer interrupted. Retry on iPhone.", "传输中断，请在 iPhone 上重试。")
            }
        default: break
        }
    }

    func stop() {
        try? input?.close()
        input = nil
        process = nil
        running = false
        starting = false
        code = nil
        pairing = false
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }

    func rotate() {
        let old = process
        stop()
        starting = true
        Task {
            // Let the old listener release the port before replacing its key.
            while old?.isRunning == true {
                try? await Task.sleep(for: .milliseconds(100))
            }
            if starting { start(rotate: true) }
        }
    }

    func copyCode() {
        guard let code else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
    }

    var qr: NSImage? {
        guard let code else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(code.utf8)
        filter.correctionLevel = "M"
        guard let image = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 6, y: 6)),
              let rendered = CIContext().createCGImage(image, from: image.extent) else { return nil }
        return NSImage(cgImage: rendered, size: .zero)
    }
}

private struct ReceiverView: View {
    @StateObject private var receiver = Receiver()
    @State private var confirmReset = false
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 12) {
                if let icon = NSImage(named: "AppIcon") {
                    Image(nsImage: icon).resizable().frame(width: 44, height: 44)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text("ClipDock").font(.title2.weight(.semibold))
                    Text(label("Wi-Fi receiver", "Wi-Fi 接收端")).foregroundStyle(.secondary)
                }
                Spacer()
                HStack(spacing: 6) {
                    Circle().fill(receiver.running ? Color.green : Color.secondary).frame(width: 8, height: 8)
                    Text(receiver.running ? label("Listening", "正在接收") : label("Stopped", "未启动"))
                }
            }
            HStack {
                Image(systemName: "externaldrive.fill").font(.title2).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 4) {
                    Text(receiver.folder?.lastPathComponent ?? label("Choose a destination", "选择存放视频的文件夹"))
                        .font(.headline).lineLimit(1)
                    if let folder = receiver.folder {
                        Text(folder.path).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary).help(folder.path)
                    }
                }
                Spacer()
                if receiver.running, let folder = receiver.folder {
                    Button(label("Show in Finder", "在访达中打开")) { NSWorkspace.shared.open(folder) }
                } else {
                    Button(label("Choose…", "选择目录…")) { receiver.choose() }.disabled(receiver.starting)
                }
            }
            .padding(16)
            .background(.quaternary.opacity(0.7), in: RoundedRectangle(cornerRadius: 14))

            if receiver.running {
                HStack(spacing: 22) {
                    if receiver.pairing, let qr = receiver.qr {
                        Image(nsImage: qr).interpolation(.none).resizable().frame(width: 198, height: 198)
                            .padding(16).background(.white, in: RoundedRectangle(cornerRadius: 14))
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        if receiver.pairing {
                            Text(label("Pair iPhone", "配对 iPhone")).font(.title3.bold())
                            Text(label("In ClipDock, open Wi-Fi Backup and scan this code on the same network.",
                                       "手机与 Mac 连同一网络，在 ClipDock 的「Wi-Fi 备份」里扫码。"))
                            Button(copied ? label("Copied", "已复制") : label("Copy pairing key", "复制配对密钥")) {
                                receiver.copyCode()
                                copied = true
                            }
                            Text(label("Keep this code private.", "配对码仅供自己的设备使用。"))
                                .foregroundStyle(.secondary).font(.caption)
                        } else {
                            Text(label("Received this session", "本次已接收")).foregroundStyle(.secondary)
                            Text("\(receiver.count)  ·  \(size(receiver.bytes))").font(.largeTitle.bold()).monospacedDigit()
                        }
                        if receiver.available >= 0 {
                            Text(label("Free space ", "剩余空间 ") + size(receiver.available)).foregroundStyle(.secondary)
                        }
                    }.fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text(label("Videos are grouped by month in the chosen folder. Keep this window open and the drive connected.",
                           "接收的视频会按拍摄月份归档。夜间请保持此窗口打开，外接盘处于连接状态。"))
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let message = receiver.message {
                Text(message).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                if receiver.running {
                    Button(receiver.pairing ? label("Hide code", "隐藏配对码") : label("Pair iPhone", "配对 iPhone")) {
                        copied = false
                        receiver.pairing.toggle()
                    }
                    Button(label("Reset pairing", "重置配对")) { confirmReset = true }
                    Spacer()
                    Button(label("Stop", "停止接收")) { receiver.stop() }
                } else {
                    Spacer()
                    Button(label("Start receiving", "开始接收")) {
                        copied = false
                        receiver.start()
                    }
                    .disabled(receiver.starting || receiver.folder == nil)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                }
            }
            if receiver.running {
                Text(label("While receiving, keep the lid open. Idle sleep is suspended.",
                           "接收期间会阻止 Mac 自动睡眠，请保持开盖。")).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(26).frame(width: 540)
        .onAppear { NSApp.applicationIconImage = NSImage(named: "AppIcon") }
        .onDisappear { receiver.stop() }
        .confirmationDialog(label("Stop current transfers and revoke the old pairing key?", "中断正在进行的传输，并让旧配对密钥失效？"),
                            isPresented: $confirmReset, titleVisibility: .visible) {
            Button(label("Reset pairing", "重置配对"), role: .destructive) {
                copied = false
                receiver.rotate()
            }
        }
    }

    private func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

@main
struct ClipDockReceiver: App {
    var body: some Scene {
        Window("ClipDock Receiver", id: "receiver") { ReceiverView() }
            .windowResizability(.contentSize)
            .defaultPosition(.center)
    }
}
