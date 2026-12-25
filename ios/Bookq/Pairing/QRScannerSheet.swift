import AVFoundation
import SwiftUI
import Vision
import VisionKit

/// Reads the code off the other device. Where that is not possible it says
/// why; the six digits can still be typed.
struct QRScannerSheet: View {
    /// What the code says, whatever that is.
    var onText: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var permission = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var isBroken = false

    var body: some View {
        NavigationStack {
            Group {
                if !DataScannerViewController.isSupported {
                    ContentUnavailableView("この端末ではカメラで読み取れません", systemImage: "qrcode.viewfinder",
                                           description: Text("6桁のコードを入力してください"))
                } else if permission == .notDetermined {
                    ProgressView()
                } else if permission != .authorized {
                    ContentUnavailableView {
                        Label("カメラの使用が許可されていません", systemImage: "camera")
                    } actions: {
                        Button("設定を開く") { UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) }
                    }
                } else if isBroken {
                    ContentUnavailableView("カメラを起動できませんでした", systemImage: "camera",
                                           description: Text("6桁のコードを入力してください"))
                } else {
                    Finder(onText: onText) { isBroken = true }.ignoresSafeArea()
                }
            }
            .navigationTitle("QRコードで参加")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("閉じる") { dismiss() } } }
        }
        .preferredColorScheme(.dark)
        .task {
            if permission == .notDetermined {
                permission = await AVCaptureDevice.requestAccess(for: .video) ? .authorized : .denied
            }
        }
    }
}

private struct Finder: UIViewControllerRepresentable {
    let onText: (String) -> Void
    let onFailure: () -> Void

    func makeCoordinator() -> Watcher { Watcher(onText, onFailure) }

    func makeUIViewController(context: Context) -> Holder {
        // Nothing but these: any barcode on the table would do otherwise.
        let s = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], isHighlightingEnabled: true)
        s.delegate = context.coordinator
        return Holder(s, onFailure)
    }

    func updateUIViewController(_ c: Holder, context: Context) {}

    /// The scanner starts only once it is on screen, and is no class to be
    /// inherited from.
    final class Holder: UIViewController {
        private let scanner: DataScannerViewController
        private let onFailure: () -> Void

        init(_ scanner: DataScannerViewController, _ onFailure: @escaping () -> Void) {
            self.scanner = scanner
            self.onFailure = onFailure
            super.init(nibName: nil, bundle: nil)
        }

        required init?(coder: NSCoder) { fatalError() }

        override func viewDidLoad() {
            super.viewDidLoad()
            addChild(scanner)
            scanner.view.frame = view.bounds
            scanner.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(scanner.view)
            scanner.didMove(toParent: self)
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard !scanner.isScanning else { return }
            do { try scanner.startScanning() } catch { onFailure() }
        }

        override func viewWillDisappear(_ animated: Bool) {
            scanner.stopScanning()
            super.viewWillDisappear(animated)
        }
    }

    final class Watcher: NSObject, DataScannerViewControllerDelegate {
        private let onText: (String) -> Void
        private let onFailure: () -> Void
        private var isDone = false

        init(_ onText: @escaping (String) -> Void, _ onFailure: @escaping () -> Void) {
            self.onText = onText
            self.onFailure = onFailure
        }

        func dataScanner(_ s: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let code) in items {
                guard !isDone, let text = code.payloadStringValue else { continue }
                isDone = true
                s.stopScanning()
                onText(text)
            }
        }

        func dataScanner(_ s: DataScannerViewController, becameUnavailableWithError e: DataScannerViewController.ScanningUnavailable) {
            if !isDone { onFailure() }
        }
    }
}
