import AVFoundation
import SwiftUI
import VisionKit

struct PairingScanner: View {
    let onCode: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var allowed = false
    @State private var unavailable = false

    var body: some View {
        NavigationStack {
            Group {
                if unavailable {
                    ContentUnavailableView(
                        L10n.tr("Camera unavailable"), systemImage: "camera.fill",
                        description: Text(L10n.tr("Allow camera access in Settings, or paste the pairing key from your Mac."))
                    )
                } else if allowed {
                    Scanner(onCode: onCode, onError: { unavailable = true })
                } else {
                    ProgressView()
                }
            }
            .navigationTitle(L10n.tr("Scan Mac pairing code"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.tr("Cancel")) { dismiss() }
                }
            }
            .task {
                guard DataScannerViewController.isSupported,
                      await AVCaptureDevice.requestAccess(for: .video),
                      DataScannerViewController.isAvailable else {
                    unavailable = true
                    return
                }
                allowed = true
            }
        }
    }
}

private struct Scanner: UIViewControllerRepresentable {
    let onCode: (String) -> Void
    let onError: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(owner: self) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])], recognizesMultipleItems: false,
            isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        Task { @MainActor in
            do { try scanner.startScanning() } catch { onError() }
        }
        return scanner
    }

    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ controller: DataScannerViewController, coordinator: Coordinator) {
        controller.stopScanning()
    }

    @MainActor final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let owner: Scanner
        var handled = false
        init(owner: Scanner) { self.owner = owner }

        func dataScanner(_ scanner: DataScannerViewController, didAdd added: [RecognizedItem], allItems: [RecognizedItem]) {
            for item in added {
                guard !handled, case .barcode(let barcode) = item, let code = barcode.payloadStringValue else { continue }
                handled = true
                scanner.stopScanning()
                owner.onCode(code)
            }
        }

        func dataScanner(_ scanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            owner.onError()
        }
    }
}
