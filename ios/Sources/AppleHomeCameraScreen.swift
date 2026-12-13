import AVFoundation
import HomeKit
import SwiftUI
import UIKit

struct AppleHomeCameraPresentation: Identifiable {
    let id = UUID()
    let name: String
    let control: HMCameraStreamControl
}

/// HomeKit renders the live stream into its own view, not into the web panel.
struct AppleHomeCameraScreen: View {
    @Environment(\.dismiss) private var dismiss
    let camera: AppleHomeCameraPresentation

    var body: some View {
        NavigationStack {
            Player(control: camera.control)
                .background(.black)
                .navigationTitle(camera.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
    }

    private struct Player: UIViewControllerRepresentable {
        let control: HMCameraStreamControl

        func makeUIViewController(context: Context) -> AppleHomeCameraPlayer {
            AppleHomeCameraPlayer(control: control)
        }

        func updateUIViewController(_ player: AppleHomeCameraPlayer, context: Context) {}

        static func dismantleUIViewController(_ player: AppleHomeCameraPlayer, coordinator: ()) {
            player.stop()
        }
    }
}

private final class AppleHomeCameraPlayer: UIViewController, HMCameraStreamControlDelegate {
    private let control: HMCameraStreamControl
    private let cameraView = HMCameraView(frame: .zero)
    private let spinner = UIActivityIndicatorView(style: .large)
    private let status = UILabel()
    private var aspectRatio: CGFloat = 16.0 / 9.0
    private var watching = false
    private var timeout: Task<Void, Never>?

    init(control: HMCameraStreamControl) {
        self.control = control
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        cameraView.contentMode = .scaleAspectFit
        cameraView.clipsToBounds = true
        cameraView.accessibilityLabel = String(localized: "Apple Home live view")
        spinner.color = .white
        status.textColor = .white
        status.textAlignment = .center
        status.font = .preferredFont(forTextStyle: .body)
        status.adjustsFontForContentSizeCategory = true
        status.numberOfLines = 0
        let feedback = UIStackView(arrangedSubviews: [spinner, status])
        feedback.axis = .vertical
        feedback.alignment = .center
        feedback.spacing = 12
        view.addSubview(cameraView)
        feedback.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(feedback)
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            feedback.centerYAnchor.constraint(equalTo: safe.centerYAnchor),
            feedback.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 20),
            feedback.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -20),
            status.widthAnchor.constraint(lessThanOrEqualTo: feedback.widthAnchor),
        ])
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let available = view.safeAreaLayoutGuide.layoutFrame
        guard available.width > 0, available.height > 0 else { return }
        // HMCameraView can fill its bounds, so give it a frame shaped like the feed.
        cameraView.frame = AVMakeRect(aspectRatio: CGSize(width: aspectRatio, height: 1), insideRect: available)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !watching else { return }
        watching = true
        status.text = String(localized: "Connecting…")
        spinner.startAnimating()
        control.delegate = self
        control.startStream()
        timeout = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            guard !Task.isCancelled, let self, self.watching else { return }
            self.stop()
            self.status.text = String(localized: "The Apple Home camera is unavailable.")
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        stop()
        super.viewWillDisappear(animated)
    }

    func stop() {
        timeout?.cancel()
        timeout = nil
        cameraView.cameraSource = nil
        spinner.stopAnimating()
        guard watching else { return }
        watching = false
        control.delegate = nil
        control.stopStream()
    }

    nonisolated func cameraStreamControlDidStartStream(_ cameraStreamControl: HMCameraStreamControl) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.watching, let stream = self.control.cameraStream else { return }
            self.timeout?.cancel()
            self.timeout = nil
            self.spinner.stopAnimating()
            self.status.text = nil
            let ratio = stream.aspectRatio
            self.aspectRatio = ratio.isFinite && ratio > 0 ? CGFloat(ratio) : 16.0 / 9.0
            self.view.setNeedsLayout()
            self.view.layoutIfNeeded()
            self.cameraView.cameraSource = stream
        }
    }

    nonisolated func cameraStreamControl(_ cameraStreamControl: HMCameraStreamControl, didStopStreamWithError error: Error?) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.watching else { return }
            self.watching = false
            self.control.delegate = nil
            self.stop()
            self.status.text = String(localized: "The Apple Home camera is unavailable.")
        }
    }
}

/// Renders one foreground preview over a visible slot in the bundled panel. No image data or
/// camera URL crosses the web bridge. The overlay never receives touches.
@MainActor
final class AppleHomeLivePreview: NSObject, HMCameraStreamControlDelegate {
    private let picture = HMCameraView(frame: .zero)
    private var control: HMCameraStreamControl?
    private var retiring: HMCameraStreamControl?
    private var failedID: String?
    private var currentID: String?
    private var startTime = TimeInterval.zero
    private var leaseUntil = TimeInterval.zero
    private var watchdog: Task<Void, Never>?
    private var muted = false
    private weak var webView: WKWebView?
    private var slot = CGRect.zero

    var hasStopped: Bool { retiring == nil || retiring?.streamState == .notStreaming }

    override init() {
        super.init()
        picture.isUserInteractionEnabled = false
        picture.accessibilityElementsHidden = true
        picture.contentMode = .scaleAspectFit
        picture.clipsToBounds = true
        picture.layer.cornerRadius = 6
    }

    func show(id: String, control: HMCameraStreamControl, slot: CGRect, in view: WKWebView) {
        guard view.window != nil, view.bounds.insetBy(dx: -1, dy: -1).contains(slot),
              slot.width >= 40, slot.height >= 24 else { clear(); return }
        if currentID != id {
            clear()
            currentID = id
            failedID = nil
        }
        self.slot = slot
        leaseUntil = ProcessInfo.processInfo.systemUptime + 1.5
        if self.control === control {
            if picture.superview !== view { view.addSubview(picture) }
            render()
            return
        }
        guard failedID != id, hasStopped, control.streamState == .notStreaming else { return }
        retiring = nil
        self.control = control
        webView = view
        picture.isHidden = true
        view.addSubview(picture)
        startTime = ProcessInfo.processInfo.systemUptime
        control.delegate = self
        control.startStream()
        watchdog = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled, let self else { return }
                let now = ProcessInfo.processInfo.systemUptime
                if now > self.leaseUntil || self.webView?.window == nil { self.clear(); return }
                if !self.muted, now - self.startTime > 12 { self.fail(); return }
            }
        }
    }

    func clear() {
        watchdog?.cancel()
        watchdog = nil
        picture.cameraSource = nil
        picture.isHidden = true
        picture.removeFromSuperview()
        muted = false
        if let control {
            control.delegate = nil
            retiring = control
            control.stopStream()
        }
        control = nil
        webView = nil
    }

    private func fail() {
        failedID = currentID
        clear()
    }

    private func render() {
        guard ProcessInfo.processInfo.systemUptime <= leaseUntil, webView?.window != nil,
              muted, let stream = control?.cameraStream else { return }
        let ratio = stream.aspectRatio
        picture.frame = AVMakeRect(aspectRatio: CGSize(width: ratio.isFinite && ratio > 0 ? CGFloat(ratio) : 16.0 / 9.0,
                                                       height: 1), insideRect: slot)
        if picture.cameraSource !== stream { picture.cameraSource = stream }
        picture.isHidden = false
    }

    nonisolated func cameraStreamControlDidStartStream(_ cameraStreamControl: HMCameraStreamControl) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.control === cameraStreamControl,
                  let stream = cameraStreamControl.cameraStream else { return }
            // The card is silent. Attach the camera source only once HomeKit confirms mute.
            stream.updateAudioStreamSetting(.muted) { [weak self] error in
                DispatchQueue.main.async {
                    guard let self, self.control === cameraStreamControl,
                          cameraStreamControl.cameraStream === stream else { return }
                    guard error == nil else { self.fail(); return }
                    self.muted = true
                    self.render()
                }
            }
        }
    }

    nonisolated func cameraStreamControl(_ cameraStreamControl: HMCameraStreamControl, didStopStreamWithError error: Error?) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.control === cameraStreamControl, cameraStreamControl.streamState == .notStreaming else { return }
            self.fail()
        }
    }
}

/// Keep one native preview per distinct, visible Apple Home profile.
@MainActor
final class AppleHomeLivePreviews {
    struct Slot {
        let id: String
        let control: HMCameraStreamControl
        let rect: CGRect
    }
    private var active: [String: AppleHomeLivePreview] = [:]
    private var stopping: [AppleHomeLivePreview] = []

    var hasStopped: Bool {
        active.isEmpty && stopping.allSatisfy { $0.hasStopped }
    }

    func show(_ slots: [Slot], in view: WKWebView) {
        guard view.window != nil else { clear(); return }
        let ids = Set(slots.map(\.id))
        for id in Array(active.keys) where !ids.contains(id) { retire(id) }
        stopping.removeAll { $0.hasStopped }
        for slot in slots {
            if let player = active[slot.id] {
                player.show(id: slot.id, control: slot.control, slot: slot.rect, in: view)
            } else if stopping.isEmpty {
                // Let off-screen sessions release their resources before starting new ones.
                let player = AppleHomeLivePreview()
                active[slot.id] = player
                player.show(id: slot.id, control: slot.control, slot: slot.rect, in: view)
            }
        }
    }

    func clear() {
        for id in Array(active.keys) { retire(id) }
        stopping.removeAll { $0.hasStopped }
    }

    private func retire(_ id: String) {
        guard let player = active.removeValue(forKey: id) else { return }
        player.clear()
        if !player.hasStopped { stopping.append(player) }
    }
}
