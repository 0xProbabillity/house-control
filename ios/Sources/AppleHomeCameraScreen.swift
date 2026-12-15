import AVFoundation
import HomeKit
import SwiftUI
import UIKit
import WebKit

struct AppleHomeCameraPresentation: Identifiable {
    let id = UUID()
    let profileID: String
    let name: String
    let profile: HMCameraProfile
    let control: HMCameraStreamControl
}

/// HomeKit renders the live stream into its own view, not into the web panel.
struct AppleHomeCameraScreen: View {
    @Environment(\.dismiss) private var dismiss
    @State private var soundOn = false
    let camera: AppleHomeCameraPresentation

    var body: some View {
        NavigationStack {
            Player(control: camera.control, soundOn: soundOn)
                .background(.black)
                .navigationTitle(camera.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if camera.profile.microphoneControl != nil {
                        ToolbarItem(placement: .topBarLeading) {
                            Button { soundOn.toggle() } label: {
                                Image(systemName: soundOn ? "speaker.wave.2.fill" : "speaker.slash.fill")
                            }
                            .accessibilityLabel(soundOn ? String(localized: "Mute") : String(localized: "Unmute"))
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
    }

    private struct Player: UIViewControllerRepresentable {
        let control: HMCameraStreamControl
        let soundOn: Bool

        func makeUIViewController(context: Context) -> AppleHomeCameraPlayer {
            AppleHomeCameraPlayer(control: control, soundOn: soundOn)
        }

        func updateUIViewController(_ player: AppleHomeCameraPlayer, context: Context) {
            player.setSound(soundOn)
        }

        static func dismantleUIViewController(_ player: AppleHomeCameraPlayer, coordinator: ()) {
            player.stop()
        }
    }
}

private final class AppleHomeCameraPlayer: UIViewController, HMCameraStreamControlDelegate {
    private let control: HMCameraStreamControl
    private var soundOn: Bool
    private let cameraView = HMCameraView(frame: .zero)
    private let spinner = UIActivityIndicatorView(style: .large)
    private let status = UILabel()
    private lazy var retryButton: UIButton = {
        var config = UIButton.Configuration.filled()
        config.title = String(localized: "Try again")
        config.cornerStyle = .capsule
        let button = UIButton(configuration: config, primaryAction: UIAction { [weak self] _ in
            self?.startStream()
        })
        button.isHidden = true
        return button
    }()
    private var aspectRatio: CGFloat = 16.0 / 9.0
    private var watching = false
    private var timeout: Task<Void, Never>?

    init(control: HMCameraStreamControl, soundOn: Bool) {
        self.control = control
        self.soundOn = soundOn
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
        let feedback = UIStackView(arrangedSubviews: [spinner, status, retryButton])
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
        startStream()
    }

    override func viewWillDisappear(_ animated: Bool) {
        stop()
        super.viewWillDisappear(animated)
    }

    func setSound(_ on: Bool) {
        guard on != soundOn else { return }
        soundOn = on
        applyAudioSetting()
    }

    private func startStream() {
        guard !watching else { return }
        watching = true
        UIApplication.shared.isIdleTimerDisabled = true
        retryButton.isHidden = true
        status.text = String(localized: "Connecting…")
        spinner.startAnimating()
        control.delegate = self
        control.startStream()
        timeout?.cancel()
        timeout = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            guard !Task.isCancelled, let self, self.watching else { return }
            self.stop()
            self.status.text = String(localized: "The Apple Home camera is unavailable.")
            self.retryButton.isHidden = false
        }
    }

    private func applyAudioSetting() {
        guard watching, let stream = control.cameraStream else { return }
        let wanted: HMCameraAudioStreamSetting = soundOn ? .incomingAudioAllowed : .muted
        guard stream.audioStreamSetting != wanted else { return }
        if soundOn {
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try? session.setActive(true)
        }
        stream.updateAudioStreamSetting(wanted) { _ in }
    }

    func stop() {
        timeout?.cancel()
        timeout = nil
        cameraView.cameraSource = nil
        spinner.stopAnimating()
        UIApplication.shared.isIdleTimerDisabled = false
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
            self.retryButton.isHidden = true
            let ratio = stream.aspectRatio
            self.aspectRatio = ratio.isFinite && ratio > 0 ? CGFloat(ratio) : 16.0 / 9.0
            self.view.setNeedsLayout()
            self.view.layoutIfNeeded()
            self.cameraView.cameraSource = stream
            self.applyAudioSetting()
        }
    }

    nonisolated func cameraStreamControl(_ cameraStreamControl: HMCameraStreamControl, didStopStreamWithError error: Error?) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.watching else { return }
            self.stop()
            self.status.text = String(localized: "The Apple Home camera is unavailable.")
            self.retryButton.isHidden = false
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
    private var currentID: String?
    private var startTime = TimeInterval.zero
    private var leaseUntil = TimeInterval.zero
    private var retryAfter = TimeInterval.zero
    private var watchdog: Task<Void, Never>?
    private var muted = false
    private weak var webView: WKWebView?
    private var slot = CGRect.zero

    var hasStopped: Bool { retiring == nil || retiring?.streamState == .notStreaming }
    var currentControl: HMCameraStreamControl? { control }

    func holds(control target: HMCameraStreamControl) -> Bool {
        control === target || retiring === target
    }

    override init() {
        super.init()
        picture.isUserInteractionEnabled = false
        picture.accessibilityElementsHidden = true
        picture.contentMode = .scaleAspectFit
        picture.clipsToBounds = true
        picture.layer.cornerRadius = 14
    }

    func show(id: String, control: HMCameraStreamControl, slot: CGRect, cornerRadius: CGFloat, in view: WKWebView) {
        guard view.window != nil, view.bounds.insetBy(dx: -1, dy: -1).contains(slot),
              slot.width >= 40, slot.height >= 24 else { clear(); return }
        if currentID != id {
            clear()
            currentID = id
            retryAfter = 0
        }
        self.slot = slot
        picture.layer.cornerRadius = cornerRadius
        leaseUntil = ProcessInfo.processInfo.systemUptime + 1.5
        if self.control === control {
            if picture.superview !== view { view.addSubview(picture) }
            render()
            return
        }
        guard ProcessInfo.processInfo.systemUptime >= retryAfter,
              hasStopped, control.streamState == .notStreaming else { return }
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
        retryAfter = ProcessInfo.processInfo.systemUptime + 15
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
            // The card is silent; video-only cameras start muted and may reject audio updates.
            if stream.audioStreamSetting == .muted {
                self.muted = true
                self.render()
                return
            }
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
            guard let self, self.control === cameraStreamControl else { return }
            self.fail()
        }
    }
}

/// Keep one native preview per distinct, visible Apple Home profile, capped at `maxConcurrent`.
@MainActor
final class AppleHomeLivePreviews {
    struct Slot {
        let id: String
        let control: HMCameraStreamControl
        let rect: CGRect
        let cornerRadius: CGFloat
    }
    static let maxConcurrent = 2

    private var active: [String: AppleHomeLivePreview] = [:]
    private var stopping: [AppleHomeLivePreview] = []
    private var sweepTask: Task<Void, Never>?

    func hasStopped(control target: HMCameraStreamControl) -> Bool {
        !active.values.contains { $0.holds(control: target) }
            && stopping.allSatisfy { !$0.holds(control: target) || $0.hasStopped }
    }

    func prune(keeping valid: (String, HMCameraStreamControl?) -> Bool) {
        for id in Array(active.keys) {
            if let player = active[id], !valid(id, player.currentControl) { retire(id) }
        }
        stopping.removeAll { $0.hasStopped }
    }

    func show(_ slots: [Slot], in view: WKWebView) {
        guard view.window != nil else { clear(); return }
        let capped = Array(slots.prefix(Self.maxConcurrent))
        let ids = Set(capped.map(\.id))
        for id in Array(active.keys) where !ids.contains(id) { retire(id) }
        stopping.removeAll { $0.hasStopped }
        for slot in capped {
            if let player = active[slot.id] {
                player.show(id: slot.id, control: slot.control, slot: slot.rect, cornerRadius: slot.cornerRadius, in: view)
            } else if stopping.count + active.count < Self.maxConcurrent {
                let player = AppleHomeLivePreview()
                active[slot.id] = player
                player.show(id: slot.id, control: slot.control, slot: slot.rect, cornerRadius: slot.cornerRadius, in: view)
            }
        }
    }

    func clear() {
        for id in Array(active.keys) { retire(id) }
        stopping.removeAll { $0.hasStopped }
        if stopping.isEmpty { sweepTask?.cancel(); sweepTask = nil }
    }

    private func retire(_ id: String) {
        guard let player = active.removeValue(forKey: id) else { return }
        player.clear()
        if !player.hasStopped {
            stopping.append(player)
            scheduleSweep()
        }
    }

    private func scheduleSweep() {
        guard sweepTask == nil, !stopping.isEmpty else { return }
        sweepTask = Task { @MainActor [weak self] in
            defer { self?.sweepTask = nil }
            for _ in 0..<20 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, let self else { return }
                self.stopping.removeAll { $0.hasStopped }
                if self.stopping.isEmpty { return }
            }
        }
    }
}
