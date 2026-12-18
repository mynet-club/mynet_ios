import SwiftUI
import AVFoundation
import UIKit

struct QRScannerView: View {
    let onFound: (String) -> Void
    let onCancel: () -> Void

    private var hasCamera: Bool {
        AVCaptureDevice.default(for: .video) != nil
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if hasCamera {
                ScannerRepresentable(onFound: onFound)
                    .ignoresSafeArea()
                VStack {
                    HStack {
                        Button(action: onCancel) {
                            Text("关闭")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.black.opacity(0.55)))
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    Spacer()
                    Text("对准 MyNet 配对二维码")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.black.opacity(0.55)))
                        .padding(.bottom, 40)
                }
            } else {
                VStack(spacing: 14) {
                    Image(systemName: "qrcode.viewfinder")
                        .font(.system(size: 56))
                        .foregroundColor(.white.opacity(0.85))
                    Text("当前设备没有可用摄像头（模拟器）")
                        .font(.system(size: 14))
                        .foregroundColor(.white.opacity(0.85))
                    Button("模拟扫码结果") {
                        let token = String(repeating: "a1b2c3d4", count: 8)
                        onFound("mynet://claim?gateway=gw.mynet.club&token=\(token)&node=1006")
                    }
                    .buttonStyle(PrimaryButtonStyle(bg: Palette.blueDark, radius: 10, height: 42))
                    .frame(width: 200)
                    Button("关闭", action: onCancel)
                        .buttonStyle(PrimaryButtonStyle(bg: Palette.slateSoft, fg: Palette.textBody, radius: 10, height: 42))
                        .frame(width: 200)
                }
                .padding(24)
            }
        }
    }
}

private struct ScannerRepresentable: UIViewControllerRepresentable {
    let onFound: (String) -> Void

    func makeUIViewController(context: Context) -> ScannerViewController {
        let vc = ScannerViewController()
        vc.onFound = onFound
        return vc
    }

    func updateUIViewController(_ uiViewController: ScannerViewController, context: Context) {}
}

final class ScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onFound: ((String) -> Void)?

    private let session = AVCaptureSession()
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var handled = false
    private let sessionQueue = DispatchQueue(label: "club.mynet.qr.session")

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        configureSession()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if !session.isRunning {
            sessionQueue.async { [weak self] in self?.session.startRunning() }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if session.isRunning {
            sessionQueue.async { [weak self] in self?.session.stopRunning() }
        }
    }

    private func configureSession() {
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else { return }
        session.addInput(input)

        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else { return }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        if output.availableMetadataObjectTypes.contains(.qr) {
            output.metadataObjectTypes = [.qr]
        }

        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        view.layer.addSublayer(layer)
        previewLayer = layer
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput,
                        didOutput metadataObjects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        guard !handled,
              let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              obj.type == .qr,
              let code = obj.stringValue,
              !code.isEmpty else { return }
        handled = true
        sessionQueue.async { [weak self] in self?.session.stopRunning() }
        onFound?(code)
    }
}
