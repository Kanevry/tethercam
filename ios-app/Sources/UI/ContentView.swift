import AVFoundation
import SwiftUI
import UIKit

@MainActor
final class AppModel: ObservableObject {
    /// What the single status line says. Nothing else is shown on the main
    /// screen, so this enum is the whole main-screen state.
    enum Link {
        case waiting
        case connected
        case streaming
    }

    @Published var listenerState = ""
    @Published var stats = UsbServer.Stats()
    @Published var selectedCameraId: UInt8 = 0
    @Published var cameraDenied = false
    /// Refreshed once per second from the server tick — no extra timer.
    @Published var leveler = HorizonLeveler.Telemetry()

    /// Defaults that are not offered as main-screen switches: the phone hangs in
    /// a mount whose orientation the app cannot know, so levelling on is the only
    /// answer that is right without being told. All three live under "Advanced".
    @Published var autoRotation = true { didSet { capture.autoRotation = autoRotation } }
    @Published var horizonLeveling = true { didSet { capture.horizonLeveling = horizonLeveling } }
    @Published var manualRotation: Int = 0 {
        didSet { capture.manualRotationAngle = CGFloat(manualRotation) }
    }
    /// Mute switch for the microphone half of the stream. The encoder keeps
    /// running while this is on; only the finished packets are dropped.
    @Published var audioMuted = false { didSet { capture.audioMuted = audioMuted } }
    /// Mirrored from the audio capture on the one-second stats tick, so the
    /// settings sheet can explain a mute switch that has nothing to mute.
    @Published var audioDenied = false
    /// True for five seconds after the phone turned a second receiver away with
    /// ERROR 1 BUSY. Informational, not a fault: the take that is already running
    /// keeps running, the other Mac receiver is the one that has to quit.
    @Published var showBusyHint = false

    /// Last seen rejection count, so a *new* rejection re-arms the hint instead of
    /// the flag latching on the first one.
    private var lastBusyRejections: UInt32 = 0
    private var busyHintHide: Task<Void, Never>?

    let capture = CaptureEngine()
    private lazy var server = UsbServer(capture: capture)
    private var started = false

    var cameras: [CameraDescriptor] { capture.descriptors }

    var link: Link {
        if stats.streaming && stats.width > 0 { return .streaming }
        return stats.connected ? .connected : .waiting
    }

    /// "1080p30" — the shorthand a streamer reads at a glance.
    var formatLabel: String {
        stats.width > 0 ? "\(stats.height)p\(stats.targetFps)" : ""
    }

    func boot() {
        // Always on: a phone that sleeps mid-stream is the single most common
        // way this setup fails, and there is no case where sleeping is wanted.
        UIApplication.shared.isIdleTimerDisabled = true
        guard !started else { return }
        started = true
        server.onListenerState = { [weak self] s in
            Task { @MainActor in self?.listenerState = s }
        }
        server.onStats = { [weak self] s in
            Task { @MainActor in
                self?.noteBusy(s.busyRejections)
                self?.stats = s
                if let c = self?.capture {
                    self?.leveler = c.levelerTelemetry
                    self?.audioDenied = c.audio.micDenied
                }
            }
        }
        // Straight to the system alert. The purpose string in Info.plist is the
        // explanation; a separate onboarding page in front of it only adds a tap.
        capture.requestAccess { [weak self] ok in
            Task { @MainActor in
                guard let self else { return }
                self.cameraDenied = !ok
                guard ok else { return }
                // Picture first, link second: the camera comes up as soon as the
                // app is open, so the screen shows the framing instead of black
                // while it waits for the Mac.
                self.capture.startPreview(cameraId: self.selectedCameraId)
                self.server.start()
            }
        }
    }

    /// The phone's lens choice. Goes through the server so a running stream is
    /// restarted with the new camera and the same format; while nothing streams
    /// it is only remembered and applied to the next START.
    func selectCamera(_ id: UInt8) {
        guard capture.cameras.contains(where: { $0.id == id }) else { return }
        selectedCameraId = id
        server.selectCamera(id)
        // While nothing streams the state machine only remembers the choice, so
        // the preview has to follow on its own. During a take the server swaps
        // the lens itself; racing it with a preview reconfigure here is how a
        // 720p CONFIG leaked to the receiver (#4).
        guard !stats.streaming, !capture.isEncoding else { return }
        capture.startPreview(cameraId: id)
    }

    /// Shows the BUSY card when the rejection counter moved. Restarting the
    /// five-second window on every new rejection is deliberate: someone who tries
    /// the second receiver twice should get the answer twice.
    private func noteBusy(_ count: UInt32) {
        guard count != lastBusyRejections else { return }
        lastBusyRejections = count
        busyHintHide?.cancel()
        withAnimation { showBusyHint = true }
        busyHintHide = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            withAnimation { self?.showBusyHint = false }
        }
    }

    func refreshPermission() {
        cameraDenied = AVCaptureDevice.authorizationStatus(for: .video) == .denied
    }

    /// Called when the app comes back to the foreground: iOS may have stopped
    /// the session while backgrounded, and the sleep timer has to be pinned again.
    func resumePreview() {
        UIApplication.shared.isIdleTimerDisabled = true
        capture.startPreview(cameraId: selectedCameraId)
    }

    func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}

struct ContentView: View {
    @StateObject private var model = AppModel()
    @AppStorage("horizonLeveling") private var horizonLeveling = true
    /// Persisted like the leveller: a mount does not change between launches, so
    /// neither should the answer to how the picture is turned.
    @AppStorage("autoRotation") private var autoRotation = true
    @AppStorage("manualRotation") private var manualRotation = 0
    /// Off by default: a camera that silently sends no sound is the worse
    /// surprise of the two.
    @AppStorage("audioMuted") private var audioMuted = false
    /// Back wide (id 0) is the default: it is the lens a phone in a mount is
    /// pointed with unless someone says otherwise.
    @AppStorage("preferredCameraId") private var preferredCameraId = 0
    @Environment(\.scenePhase) private var scenePhase
    @State private var showSettings = false
    @State private var screenBlackout = false
    @State private var showForegroundBanner = false
    @State private var wasBackgrounded = false
    /// Name of the lens just switched to by double-tap; nil hides the toast.
    @State private var cameraToast: String?
    @State private var cameraToastHide: Task<Void, Never>?

    var body: some View {
        ZStack(alignment: .top) {
            // The preview is the bottom layer, so the double-tap only sees
            // touches the overlay above did not claim (gear button, settings
            // button on the permission card). Spacers and padding in the
            // overlay are not hit-testable and let the tap through.
            CameraPreview(session: model.capture.session) { layer in
                model.capture.previewLayer = layer
            }
            .background(Color.black)
            .ignoresSafeArea()
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { cycleCamera() }
            .accessibilityLabel(Text("preview.doubleTapHint"))

            // Toast for the lens change, bottom centre and never in the way of
            // the next double-tap.
            if let cameraToast {
                VStack {
                    Spacer()
                    Text(cameraToast)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(.black.opacity(0.45)))
                        .padding(.bottom, 24)
                }
                .frame(maxWidth: .infinity)
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top) {
                    StatusPill(link: model.link, format: model.formatLabel,
                               receiver: model.stats.receiver,
                               muted: model.audioMuted)
                    Spacer()
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) { screenBlackout = true }
                    } label: {
                        Image(systemName: "moon.fill")
                            .font(.title3)
                            .padding(10)
                            .background(Circle().fill(.black.opacity(0.45)))
                            .foregroundStyle(.white)
                    }
                    .accessibilityLabel(Text("preview.blackout"))
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape.fill")
                            .font(.title3)
                            .padding(10)
                            .background(Circle().fill(.black.opacity(0.45)))
                            .foregroundStyle(.white)
                    }
                    .accessibilityLabel(Text("settings.title"))
                }

                // One sentence, and only while nothing has connected yet.
                if model.link == .waiting && !model.cameraDenied {
                    OverlayText(key: "hint.firstRun")
                }
                if model.cameraDenied {
                    PermissionDeniedCard(onOpenSettings: { model.openSystemSettings() })
                }
                if model.showBusyHint {
                    OverlayText(key: "status.busy", tint: .orange)
                        .transition(.opacity)
                }
                if showForegroundBanner {
                    OverlayText(key: "banner.foreground", tint: .orange)
                        .transition(.opacity)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)

            if screenBlackout {
                ZStack {
                    Color.black.ignoresSafeArea()
                    VStack {
                        Spacer()
                        Text("preview.blackoutHint")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.25))
                            .padding(.bottom, 32)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.2)) { screenBlackout = false }
                }
                .transition(.opacity)
            }
        }
        .statusBarHidden(true)
        .onAppear {
            model.horizonLeveling = horizonLeveling
            model.autoRotation = autoRotation
            model.manualRotation = manualRotation
            model.audioMuted = audioMuted
            model.boot()
            model.selectCamera(UInt8(clamping: preferredCameraId))
        }
        .onChange(of: horizonLeveling) { _, on in model.horizonLeveling = on }
        .onChange(of: autoRotation) { _, on in model.autoRotation = on }
        .onChange(of: manualRotation) { _, a in model.manualRotation = a }
        .onChange(of: audioMuted) { _, on in model.audioMuted = on }
        .onChange(of: preferredCameraId) { _, id in model.selectCamera(UInt8(clamping: id)) }
        .onChange(of: scenePhase) { _, phase in handleScenePhase(phase) }
        .sheet(isPresented: $showSettings) {
            SettingsSheet(model: model, horizonLeveling: $horizonLeveling,
                          autoRotation: $autoRotation,
                          manualRotation: $manualRotation,
                          audioMuted: $audioMuted,
                          preferredCameraId: $preferredCameraId)
        }
    }

    /// Double-tap on the preview: the next lens in list order. Goes through
    /// `preferredCameraId` so the existing onChange restarts a running stream
    /// and the choice survives a relaunch, exactly like a pick in Settings.
    private func cycleCamera() {
        guard let next = CameraCycle.next(after: model.selectedCameraId, in: model.cameras),
              let name = model.cameras.first(where: { $0.id == next })?.displayName
        else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        preferredCameraId = Int(next)
        UIAccessibility.post(notification: .announcement, argument: name)

        cameraToastHide?.cancel()
        withAnimation(.easeOut(duration: 0.15)) { cameraToast = name }
        cameraToastHide = Task {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.25)) { cameraToast = nil }
        }
    }

    private func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .background:
            wasBackgrounded = true
        case .active:
            model.refreshPermission()
            if !model.cameraDenied { model.resumePreview() }
            guard wasBackgrounded else { return }
            wasBackgrounded = false
            withAnimation { showForegroundBanner = true }
            Task {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                withAnimation { showForegroundBanner = false }
            }
        default:
            break
        }
    }
}

/// The whole main-screen UI: a dot and a sentence.
struct StatusPill: View {
    let link: AppModel.Link
    let format: String
    /// Who is on the other end, so "connected" can name the Mac app, OBS or the
    /// receiver's own name instead of always claiming OBS.
    var receiver: ReceiverInfo?
    var muted: Bool = false

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(color).frame(width: 10, height: 10)
            text.font(.footnote.weight(.medium)).foregroundStyle(.white)
            // Only while a take runs: a mute switch flipped in advance is a
            // setting, a muted live stream is something to notice.
            if muted && link == .streaming {
                Image(systemName: "mic.slash.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .accessibilityLabel(Text("settings.audioMuted"))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Capsule().fill(.black.opacity(0.45)))
        .accessibilityElement(children: .combine)
    }

    private var text: Text {
        switch link {
        case .waiting: return Text("status.waiting")
        case .connected:
            let (key, name) = ReceiverStatus.connected(for: receiver)
            guard let name else { return Text(LocalizedStringKey(key)) }
            return Text(String(format: String(localized: String.LocalizationValue(key)), name))
        case .streaming:
            return Text(String(format: String(localized: "status.streaming"), format))
        }
    }

    /// Traffic light, and never red: waiting for the Mac is not a fault.
    private var color: Color {
        switch link {
        case .waiting: return .orange
        case .connected: return .yellow
        case .streaming: return .green
        }
    }
}

struct OverlayText: View {
    let key: LocalizedStringKey
    var tint: Color = .white

    var body: some View {
        Text(key)
            .font(.footnote)
            .foregroundStyle(tint)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Capsule().fill(.black.opacity(0.45)))
    }
}

struct PermissionDeniedCard: View {
    var onOpenSettings: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("perm.denied.title").font(.footnote.weight(.semibold))
                Text("perm.denied.body").font(.caption2)
            }
            Button(action: onOpenSettings) {
                Text("perm.openSettings").font(.caption)
            }
            .buttonStyle(.borderedProminent)
        }
        .foregroundStyle(.white)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.red.opacity(0.75)))
    }
}

/// Everything that is not the picture. Camera choice first, because that is the
/// only setting most people ever touch; the rest is folded away.
struct SettingsSheet: View {
    @ObservedObject var model: AppModel
    @Binding var horizonLeveling: Bool
    @Binding var autoRotation: Bool
    @Binding var manualRotation: Int
    @Binding var audioMuted: Bool
    @Binding var preferredCameraId: Int
    @Environment(\.dismiss) private var dismiss
    @State private var showAdvanced = false
    @State private var showDiagnostics = false

    var body: some View {
        NavigationStack {
            List {
                Section("settings.camera") {
                    // Plain rows with a checkmark instead of a Picker: the popup
                    // menu variant becomes unreadable once four lenses are listed.
                    ForEach(model.cameras, id: \.id) { c in
                        Button {
                            // Persist first; the onChange in ContentView is what
                            // restarts a running capture on the new lens.
                            preferredCameraId = Int(c.id)
                        } label: {
                            HStack {
                                Text(c.displayName).foregroundStyle(.primary)
                                Spacer()
                                if model.selectedCameraId == c.id {
                                    Image(systemName: "checkmark").foregroundStyle(.tint)
                                }
                            }
                        }
                    }
                }

                Section {
                    Toggle("settings.audioMuted", isOn: $audioMuted)
                    if model.audioDenied {
                        Text("settings.audioDenied")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                } header: {
                    Text("settings.audio")
                } footer: {
                    Text(LocalizedStringKey(
                        ReceiverStatus.audioFootnoteKey(for: model.stats.receiver)))
                }

                Section {
                    DisclosureGroup("settings.advanced", isExpanded: $showAdvanced) {
                        Toggle("settings.autoRotation", isOn: $autoRotation)
                        Toggle("settings.horizonLeveling", isOn: $horizonLeveling)
                            .disabled(!autoRotation)
                        if !autoRotation {
                            Picker("settings.manualAngle", selection: $manualRotation) {
                                ForEach([0, 90, 180, 270], id: \.self) { a in
                                    Text("\(a)\u{00B0}").tag(a)
                                }
                            }
                            .pickerStyle(.segmented)
                        }
                    }
                }

                Section {
                    DisclosureGroup("settings.diagnostics", isExpanded: $showDiagnostics) {
                        diagRow("diag.listener", model.listenerState)
                        diagRow("diag.connected", yesNo(model.stats.connected))
                        diagRow("diag.streaming", yesNo(model.stats.streaming))
                        diagRow("diag.receiver",
                                ReceiverStatus.diagnosticsValue(for: model.stats.receiver))
                        diagRow("diag.fps", String(format: "%.1f", model.stats.fps))
                        diagRow("diag.kbps", String(format: "%.0f", model.stats.kbps))
                        diagRow("diag.port", "\(Int(Iucm.defaultPort))")
                        diagRow("diag.wifiIp", UsbServer.localWiFiAddress() ?? "-")
                        diagRow("diag.angle", String(format: "%.0f\u{00B0} (m=%.2f)",
                                                    Double(model.capture.orientation.captureAngle),
                                                    Double(model.capture.orientation.confidence)))
                        diagRow("diag.residual", String(format: "%+.1f\u{00B0}  %.1f ms  %@ %d",
                                                        Double(model.leveler.lastResidualDeg),
                                                        model.leveler.avgMs,
                                                        String(localized: "diag.dropped"),
                                                        model.leveler.droppedFrames))
                    }
                }

                Section {
                    Link(destination: URL(string: "https://tethercam.app/#mac-app")!) {
                        Label("link.getMacApp", systemImage: "desktopcomputer")
                    }
                    Link(destination: URL(string: "https://tethercam.app/#download")!) {
                        Label("link.getPlugin", systemImage: "arrow.down.circle")
                    }
                    Link(destination: URL(string: "https://tethercam.app/privacy")!) {
                        Label("link.privacy", systemImage: "hand.raised")
                    }
                }
            }
            .navigationTitle(Text("settings.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("settings.done") { dismiss() }
                }
            }
        }
    }

    private func yesNo(_ b: Bool) -> String {
        String(localized: b ? "diag.yes" : "diag.no")
    }

    private func diagRow(_ key: LocalizedStringKey, _ value: String) -> some View {
        HStack {
            Text(key).foregroundStyle(.secondary)
            Spacer()
            Text(value)
        }
        .font(.system(.caption, design: .monospaced))
    }
}
