import AVKit
import SwiftUI

struct ContentView: View {
    @StateObject private var controller = AppController()
    @State private var activeDrawer: ControlDrawer? = nil
    @State private var focusReticlePoint: CGPoint? = nil
    @State private var focusHideTask: Task<Void, Never>? = nil
    @State private var showPlayerSheet: Bool = false

    enum ControlDrawer: String, Identifiable {
        case camera
        case mic
        case streamOrVlog

        var id: String { rawValue }
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // Keep mainInterface mounted underneath OLED Blackout (with previewLayer hidden)
            // so PiP sourceView stays intact and waking is instantaneous.
            mainInterface
                .allowsHitTesting(!(controller.blackoutMode && controller.appMode == .webcam))

            if controller.blackoutMode && controller.appMode == .webcam {
                OLEDBlackoutOverlayView(
                    isConnected: controller.isConnected,
                    statusLine: "\(controller.resolution.rawValue) \(Int(controller.actualFPS))fps • \(shortMicBadge(controller.activeMicOrientation)) • Pin \(controller.batteryPercent)%",
                    onUnlock: {
                        controller.setBlackout(false)
                    }
                )
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(controller.blackoutMode || controller.isRecordingVlog)
        .onAppear {
            controller.startIfNeeded()
        }
        .sheet(isPresented: $showPlayerSheet) {
            if let url = controller.lastRecordedURL {
                VlogClipPlayerSheet(url: url)
            }
        }
    }

    // MARK: - Main Interface

    private var mainInterface: some View {
        ZStack {
            if controller.permissionsGranted {
                if controller.appMode == .micOnly {
                    micOnlyDashboard
                } else {
                    CameraPreviewView(
                        session: controller.cameraEngine.session,
                        hidePreviewLayer: controller.blackoutMode && controller.appMode == .webcam,
                        onViewReady: { view in
                            controller.attachPiPSourceView(view)
                        },
                        onTapFocus: { devicePt, viewPt in
                            controller.tapToFocus(normalizedPoint: devicePt)
                            showFocusReticle(at: viewPt)
                        }
                    )
                    .ignoresSafeArea()

                    // Pro Vlog overlays: Rule-of-Thirds 3x3 Grid & Live Gyro Horizon Level
                    if controller.appMode == .vlog {
                        if controller.showGrid {
                            ruleOfThirdsOverlay
                                .ignoresSafeArea()
                                .allowsHitTesting(false)
                        }
                        if controller.showHorizonLevel {
                            HorizonLevelOverlayView(monitor: controller.horizonMonitor)
                                .allowsHitTesting(false)
                        }
                    }

                    // Animated Yellow Tap-to-Focus Reticle
                    if let pt = focusReticlePoint {
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(Color.yellow, lineWidth: 2)
                            .frame(width: 68, height: 68)
                            .position(pt)
                            .allowsHitTesting(false)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
            } else if let err = controller.permissionError {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 40))
                        .foregroundColor(.yellow)
                    Text(err)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                    Button("Mở Cài đặt") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }

            // Countdown Overlay (3..2..1) for self-timer Vlog recording
            if controller.countdownRemaining > 0 {
                Text("\(controller.countdownRemaining)")
                    .font(.system(size: 96, weight: .heavy, design: .rounded))
                    .foregroundColor(.white)
                    .shadow(color: .black.opacity(0.8), radius: 12)
                    .allowsHitTesting(false)
            }

            VStack(spacing: 0) {
                topStatusBar
                    .padding(.horizontal, 12)
                    .padding(.top, 8)

                // Toast Notification (Saved to Photos / Error)
                if let toast = controller.toastMessage {
                    HStack(spacing: 8) {
                        Image(systemName: controller.toastIsError ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                            .foregroundColor(controller.toastIsError ? .red : .green)
                        Text(toast)
                            .font(.caption.bold())
                            .lineLimit(2)
                        if !controller.toastIsError, controller.lastRecordedURL != nil {
                            Button("Xem lại") {
                                showPlayerSheet = true
                            }
                            .font(.caption.bold())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.accentColor)
                            .foregroundColor(.white)
                            .clipShape(Capsule())
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }

                Spacer()

                if let drawer = activeDrawer {
                    drawerContainer(for: drawer)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 8)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                bottomActionBar
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: activeDrawer)
        .animation(.easeInOut(duration: 0.2), value: controller.toastMessage)
    }

    // MARK: - Top Telemetry, Mode Switcher & Mic Status Bar

    private var topStatusBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                // Mode Switcher: Webcam PC <-> Quay Vlog (locked during active recording)
                HStack(spacing: 2) {
                    ForEach(AppMode.allCases) { mode in
                        Button {
                            activeDrawer = nil
                            controller.switchAppMode(mode)
                        } label: {
                            Text(mode.displayName)
                                .font(.caption2.bold())
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(
                                    controller.appMode == mode
                                        ? (mode == .vlog ? Color.red : (mode == .micOnly ? Color.green : Color.accentColor))
                                        : Color.clear
                                )
                                .foregroundColor(.white)
                                .clipShape(Capsule())
                        }
                        .disabled(controller.isRecordingVlog)
                    }
                }
                .padding(2)
                .background(.ultraThinMaterial, in: Capsule())

                Spacer()

                // Center/Right Live Indicator: Recording Timer OR Webcam Status
                if controller.appMode == .vlog {
                    if controller.isRecordingVlog {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(Color.red)
                                .frame(width: 9, height: 9)
                            Text(formatDuration(controller.recordingDurationSec))
                                .font(.caption.bold().monospacedDigit())
                            Text(String(format: "• %.0f MB", controller.recordingSizeMB))
                                .font(.caption2.monospacedDigit())
                                .foregroundColor(.white.opacity(0.85))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.red.opacity(0.35), in: Capsule())
                        .overlay(Capsule().stroke(Color.red, lineWidth: 1))
                    } else {
                        Text("\(controller.activeHardwareResText) • \(controller.vlogCodec == .hevc ? "HEVC" : "H264") • \(controller.activeHDRText)")
                            .font(.caption2.bold().monospacedDigit())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                } else if controller.appMode == .micOnly {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(controller.isConnected ? Color.green : Color.orange)
                            .frame(width: 8, height: 8)
                        Text(controller.isConnected ? "\(controller.connectionKind) • Chỉ Mic" : "Chờ PC (Chỉ Mic)")
                            .font(.caption2.bold())
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(.ultraThinMaterial, in: Capsule())
                } else {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(controller.isConnected ? Color.green : Color.orange)
                            .frame(width: 8, height: 8)
                        Text(controller.isConnected ? controller.connectionKind : "Chờ PC")
                            .font(.caption2.bold())
                        Text("• \(Int(controller.actualFPS))fps \(String(format: "%.1fM", controller.actualBitrateMbps))")
                            .font(.caption2.monospacedDigit())
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(.ultraThinMaterial, in: Capsule())
                }

                // Thermal + Battery
                HStack(spacing: 5) {
                    Text(controller.thermalLabel)
                        .font(.caption2.bold())
                        .foregroundColor(controller.thermalLabel == "Mát" ? .green : .orange)
                    HStack(spacing: 2) {
                        Image(systemName: controller.batteryCharging ? "battery.100.bolt" : "battery.75")
                        Text("\(controller.batteryPercent)%")
                    }
                    .font(.caption2.monospacedDigit())
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 5)
                .background(.ultraThinMaterial, in: Capsule())
            }

            // Second row: Mode Info (Wi-Fi TCP OR Vlog Stabilization/Storage) + Live Mic + VU + Clip
            HStack(spacing: 8) {
                if controller.appMode == .webcam || controller.appMode == .micOnly {
                    HStack(spacing: 4) {
                        Image(systemName: "wifi")
                            .font(.caption2)
                            .foregroundColor(controller.listenerReady ? .cyan : .orange)
                        Text("\(controller.wifiIP):\(StreamConstants.tcpPort) • \(controller.listenerStatusText)")
                            .font(.caption2.monospaced())
                            .foregroundColor(controller.listenerReady ? .white : .orange)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.65), in: Capsule())
                } else {
                    HStack(spacing: 5) {
                        Image(systemName: "gyroscope")
                            .font(.caption2)
                            .foregroundColor(.cyan)
                        Text("Chống rung: \(controller.activeStabilizationText)")
                            .font(.caption2.bold())
                        Text(String(format: "• Trống %.1fGB", controller.freeStorageGB))
                            .font(.caption2.monospacedDigit())
                            .foregroundColor(controller.freeStorageGB < 2.0 ? .red : .secondary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.65), in: Capsule())
                }

                Spacer()

                // Live Mic Indicator + VU Meter + Clip dot
                HStack(spacing: 5) {
                    Image(systemName: controller.micMuted ? "mic.slash.fill" : "mic.fill")
                        .font(.caption2)
                        .foregroundColor(controller.micMuted ? .red : .green)
                    Text(shortMicBadge(controller.activeMicOrientation))
                        .font(.caption2.bold())
                        .foregroundColor(micBadgeColor(controller.activeMicOrientation))
                        .lineLimit(1)
                    if controller.windFilter != .off {
                        Image(systemName: "wind")
                            .font(.system(size: 10))
                            .foregroundColor(.cyan)
                    }
                    vuMeterBar(levelDB: controller.micLevelDB, peakDB: controller.micPeakDB)
                        .frame(width: 52, height: 8)
                    if controller.isMicClipping {
                        Text("CLIP")
                            .font(.system(size: 8, weight: .black))
                            .foregroundColor(.white)
                            .padding(.horizontal, 3)
                            .background(Color.red, in: RoundedRectangle(cornerRadius: 3))
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.black.opacity(0.65), in: Capsule())
                .onTapGesture {
                    activeDrawer = (activeDrawer == .mic) ? nil : .mic
                }
            }
        }
    }

    // MARK: - Bottom Action Bar

    private var bottomActionBar: some View {
        HStack(spacing: 8) {
            if controller.appMode != .micOnly {
                // Quick lens buttons
                HStack(spacing: 5) {
                    ForEach(CameraLens.allCases) { lens in
                        if lens != .backTele || controller.hasTelephoto {
                            Button {
                                controller.selectLens(lens)
                            } label: {
                                Text(lensShortTitle(lens))
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 8)
                                    .background(controller.selectedLens == lens ? Color.accentColor : Color.black.opacity(0.65))
                                    .foregroundColor(.white)
                                    .clipShape(Capsule())
                            }
                            .disabled(controller.isRecordingVlog)
                            .opacity(controller.isRecordingVlog ? 0.45 : 1.0)
                        }
                    }
                }
            }

            Spacer()

            // Center REC button when in Quay Vlog mode
            if controller.appMode == .vlog {
                Button {
                    activeDrawer = nil
                    controller.toggleVlogRecording()
                } label: {
                    ZStack {
                        Circle()
                            .stroke(Color.white, lineWidth: 3)
                            .frame(width: 54, height: 54)
                        if controller.isRecordingVlog {
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color.red)
                                .frame(width: 24, height: 24)
                        } else if controller.countdownRemaining > 0 {
                            Image(systemName: "xmark")
                                .font(.title3.bold())
                                .foregroundColor(.yellow)
                        } else {
                            Circle()
                                .fill(Color.red)
                                .frame(width: 44, height: 44)
                        }
                    }
                }

                if let _ = controller.lastRecordedURL, !controller.isRecordingVlog {
                    Button {
                        showPlayerSheet = true
                    } label: {
                        VStack(spacing: 2) {
                            Image(systemName: "play.rectangle.fill")
                                .font(.system(size: 15))
                            Text("Xem")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .frame(width: 42, height: 42)
                        .background(Color.black.opacity(0.7))
                        .foregroundColor(.green)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                }
            }

            Spacer()

            // Drawer toggles
            drawerButton(icon: "mic.fill", label: "Mic", drawer: .mic, badgeColor: controller.micMuted ? .red : .green)
            if controller.appMode != .micOnly {
                drawerButton(icon: "camera.aperture", label: "Cam", drawer: .camera, badgeColor: nil)
                drawerButton(
                    icon: controller.appMode == .vlog ? "film.fill" : "dot.radiowaves.left.and.right",
                    label: controller.appMode == .vlog ? "4K Vlog" : "Luồng",
                    drawer: .streamOrVlog,
                    badgeColor: controller.appMode == .vlog ? .red : nil
                )
            }

            // PiP + OLED Blackout buttons (Webcam mode only)
            if controller.appMode == .webcam {
                Button {
                    activeDrawer = nil
                    controller.triggerPiPNow()
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: "pip.enter")
                            .font(.system(size: 14))
                        Text("PiP")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .frame(width: 40, height: 42)
                    .background(controller.isPiPActive ? Color.cyan.opacity(0.35) : Color.black.opacity(0.75))
                    .foregroundColor(.cyan)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.cyan.opacity(0.4), lineWidth: 1))
                }

                Button {
                    activeDrawer = nil
                    controller.toggleBlackout()
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: "moon.fill")
                            .font(.system(size: 14))
                        Text("Tắt màn")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .frame(width: 46, height: 42)
                    .background(Color.black.opacity(0.75))
                    .foregroundColor(.yellow)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.yellow.opacity(0.45), lineWidth: 1))
                }
            }
        }
    }

    private func drawerButton(icon: String, label: String, drawer: ControlDrawer, badgeColor: Color?) -> some View {
        Button {
            activeDrawer = (activeDrawer == drawer) ? nil : drawer
        } label: {
            VStack(spacing: 2) {
                Image(systemName: icon)
                    .font(.system(size: 15))
                    .foregroundColor(badgeColor ?? .white)
                Text(label)
                    .font(.system(size: 9, weight: .semibold))
            }
            .frame(width: 44, height: 42)
            .background(activeDrawer == drawer ? Color.accentColor : Color.black.opacity(0.7))
            .foregroundColor(.white)
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }
    }

    // MARK: - Control Drawers

    @ViewBuilder
    private func drawerContainer(for drawer: ControlDrawer) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                switch drawer {
                case .mic:
                    micControlDrawer
                case .camera:
                    cameraControlDrawer
                case .streamOrVlog:
                    if controller.appMode == .vlog {
                        vlogQualityDrawer
                    } else {
                        streamControlDrawer
                    }
                }
            }
            .padding(14)
        }
        .frame(maxHeight: 330)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.white.opacity(0.15), lineWidth: 1)
        )
    }

    private var micControlDrawer: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Micro Vlog & Live (Mic Dưới + Mic Sau)", systemImage: "mic.badge.plus")
                    .font(.subheadline.bold())
                Spacer()
                Button(controller.micMuted ? "Bật tiếng" : "Tắt tiếng") {
                    controller.toggleMicMute()
                }
                .font(.caption.bold())
                .buttonStyle(.borderedProminent)
                .tint(controller.micMuted ? .red : .green)
            }

            // 1-Tap healthy mic switcher for XS Max (Bottom vs Back)
            HStack(spacing: 8) {
                Button {
                    controller.selectMicSource(id: nil)
                } label: {
                    Label("Mic Dưới (Giọng mình)", systemImage: "iphone")
                        .font(.caption.bold())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(controller.activeMicOrientation.contains("Bottom") ? Color.green : Color.black.opacity(0.45))
                        .foregroundColor(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }

                Button {
                    controller.selectBackMic()
                } label: {
                    Label("Mic Sau (Cảnh/Đối diện)", systemImage: "camera.fill")
                        .font(.caption.bold())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(controller.activeMicOrientation.contains("Back") ? Color.green : Color.black.opacity(0.45))
                        .foregroundColor(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }

            // Active mic confirmation & live VU meter
            VStack(alignment: .leading, spacing: 4) {
                Text("Đang thu: \(controller.activeMicName) • Hướng: \(controller.activeMicOrientation)")
                    .font(.caption.bold())
                    .foregroundColor(micBadgeColor(controller.activeMicOrientation))
                Text("Vị trí: \(controller.activeMicLocation) • 48kHz (AAC 256kbps khi quay Vlog)")
                    .font(.caption2)
                    .foregroundColor(.secondary)

                HStack(spacing: 8) {
                    Text("VU:")
                        .font(.caption2.monospaced())
                    vuMeterBar(levelDB: controller.micLevelDB, peakDB: controller.micPeakDB)
                        .frame(height: 12)
                    Text(String(format: "%4.0f dB", controller.micLevelDB))
                        .font(.caption2.monospacedDigit())
                        .frame(width: 48, alignment: .trailing)
                }
                .padding(.top, 2)
            }
            .padding(10)
            .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))

            // Wind / Rumble High-Pass Filter (huge for outdoor vlogging)
            VStack(alignment: .leading, spacing: 4) {
                Label("Lọc gió & tiếng ù trầm (High-Pass Filter):", systemImage: "wind")
                    .font(.caption.bold())
                Picker("Wind Filter", selection: Binding(
                    get: { controller.windFilter },
                    set: { controller.setWindFilter($0) }
                )) {
                    ForEach(WindFilterMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
            }

            // Gain slider
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Tăng âm lượng (Gain + Limiter): \(String(format: "%+.1f dB", controller.micGainDB))")
                        .font(.caption.bold())
                    Spacer()
                    Button("0 dB") { controller.setMicGain(0) }
                        .font(.caption2)
                }
                Slider(
                    value: Binding(
                        get: { Double(controller.micGainDB) },
                        set: { controller.setMicGain(Float($0)) }
                    ),
                    in: -12...24,
                    step: 1
                )
            }

            // Audio session mode
            HStack {
                Text("Chế độ Audio:")
                    .font(.caption.bold())
                Picker("Audio Mode", selection: Binding(
                    get: { controller.audioPreset },
                    set: { controller.setAudioPreset($0) }
                )) {
                    ForEach(AudioSessionPreset.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
            }

            // Full physical data sources diagnostic list
            if !controller.availableMics.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Tất cả Micro vật lý trên iPhone:")
                        .font(.caption.bold())
                    ForEach(controller.availableMics) { mic in
                        Button {
                            controller.selectMicSource(id: mic.id)
                        } label: {
                            HStack {
                                Image(systemName: mic.isSelected ? "checkmark.circle.fill" : "circle")
                                    .foregroundColor(mic.isSelected ? .green : .gray)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(mic.name + (mic.isBottomCandidate ? " ★ (Mic Chân Sạc)" : ""))
                                        .font(.caption.bold())
                                        .foregroundColor(.white)
                                    Text("Hướng: \(mic.orientation) • Vị trí: \(mic.location)")
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                            }
                            .padding(7)
                            .background(mic.isSelected ? Color.green.opacity(0.2) : Color.black.opacity(0.35))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
            }
        }
    }

    private var cameraControlDrawer: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Điều khiển Camera, Màu sắc & Khung hình")
                .font(.subheadline.bold())

            // Orientation buttons
            VStack(alignment: .leading, spacing: 4) {
                Text("Hướng video (Ngang YouTube / Dọc TikTok-Shorts):")
                    .font(.caption)
                    .foregroundColor(.secondary)
                HStack(spacing: 6) {
                    ForEach(StreamOrientation.allCases) { ori in
                        Button(ori.displayName) {
                            controller.setOrientation(ori)
                        }
                        .font(.caption2.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(controller.orientation == ori ? Color.accentColor : Color.black.opacity(0.45))
                        .foregroundColor(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .disabled(controller.isRecordingVlog)
                    }
                }
            }

            // Vlog Overlays & Quick Locks
            HStack(spacing: 6) {
                Button {
                    controller.toggleAFAELock()
                } label: {
                    Label(controller.afAeLocked ? "Khóa AF/AE" : "Tự lấy nét", systemImage: controller.afAeLocked ? "lock.fill" : "lock.open")
                        .font(.caption2.bold())
                }
                .buttonStyle(.borderedProminent)
                .tint(controller.afAeLocked ? .orange : .gray)

                Button {
                    controller.toggleMirror()
                } label: {
                    Label("Lật gương", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                        .font(.caption2.bold())
                }
                .buttonStyle(.borderedProminent)
                .tint(controller.mirrored ? .blue : .gray)
                .disabled(controller.isRecordingVlog)

                if controller.appMode == .vlog {
                    Button {
                        controller.showGrid.toggle()
                    } label: {
                        Label("Lưới 3×3", systemImage: "grid")
                            .font(.caption2.bold())
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(controller.showGrid ? .cyan : .gray)

                    Button {
                        controller.toggleHorizonLevel()
                    } label: {
                        Label("Cân bằng", systemImage: "level")
                            .font(.caption2.bold())
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(controller.showHorizonLevel ? .green : .gray)
                }
            }

            // White Balance Presets (prevents color shifts mid-vlog!)
            VStack(alignment: .leading, spacing: 4) {
                Text("Cân bằng trắng (White Balance):")
                    .font(.caption.bold())
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(WhiteBalancePreset.allCases) { wb in
                            Button(wb.displayName) {
                                controller.setWhiteBalance(wb)
                            }
                            .font(.caption2.bold())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(controller.whiteBalance == wb ? Color.orange : Color.black.opacity(0.45))
                            .foregroundColor(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
            }

            // Exposure slider
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text("Bù sáng (EV): \(String(format: "%+.1f", controller.exposureBias))")
                        .font(.caption)
                    Spacer()
                    Button("0 EV") { controller.setExposureBias(0) }
                        .font(.caption2)
                }
                Slider(
                    value: Binding(
                        get: { Double(controller.exposureBias) },
                        set: { controller.setExposureBias(Float($0)) }
                    ),
                    in: -2.0...2.0,
                    step: 0.1
                )
            }

            // Smooth Cinematic Zoom presets + slider
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Zoom mượt: \(String(format: "%.1fx", controller.zoomFactor))")
                        .font(.caption)
                    Spacer()
                    ForEach([Float(1.0), 1.5, 2.0, 3.0], id: \.self) { z in
                        Button(String(format: "%.1fx", z)) {
                            controller.setZoom(z, smooth: true)
                        }
                        .font(.caption2.bold())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(abs(controller.zoomFactor - z) < 0.15 ? Color.accentColor : Color.black.opacity(0.45))
                        .foregroundColor(.white)
                        .clipShape(Capsule())
                    }
                }
                Slider(
                    value: Binding(
                        get: { Double(controller.zoomFactor) },
                        set: { controller.setZoom(Float($0), smooth: false) }
                    ),
                    in: 1.0...5.0,
                    step: 0.1
                )
            }

            // Rear Torch (Flashlight)
            if controller.selectedLens != .front {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Đèn Flash trợ sáng: \(Int(controller.torchLevel * 100))%")
                        .font(.caption)
                    Slider(
                        value: Binding(
                            get: { Double(controller.torchLevel) },
                            set: { controller.setTorch(Float($0)) }
                        ),
                        in: 0.0...1.0,
                        step: 0.1
                    )
                }
            }
        }
    }

    private var vlogQualityDrawer: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Cài đặt Quay Vlog Max Chất Lượng (XS Max)", systemImage: "film")
                    .font(.subheadline.bold())
                Spacer()
                if controller.isRecordingVlog {
                    Text("Đang quay (Khóa cài đặt)")
                        .font(.caption2.bold())
                        .foregroundColor(.red)
                }
            }

            // Resolution & FPS presets (including 4K 60 / 4K 30 / 4K 24 Cinematic!)
            VStack(alignment: .leading, spacing: 5) {
                Text("Độ phân giải & Khung hình:")
                    .font(.caption.bold())
                HStack(spacing: 6) {
                    vlogPresetButton("4K 60", res: .p2160, fps: 60)
                    vlogPresetButton("4K 30", res: .p2160, fps: 30)
                    vlogPresetButton("4K 24", res: .p2160, fps: 24)
                }
                HStack(spacing: 6) {
                    vlogPresetButton("1080p 60", res: .p1080, fps: 60)
                    vlogPresetButton("1080p 30", res: .p1080, fps: 30)
                    vlogPresetButton("1080p 24", res: .p1080, fps: 24)
                }
            }
            .disabled(controller.isRecordingVlog)

            // Codec & Quality Tier
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Codec:")
                        .font(.caption.bold())
                    Picker("Codec", selection: $controller.vlogCodec) {
                        ForEach(VlogCodec.allCases) { c in
                            Text(c.displayName).tag(c)
                        }
                    }
                    .pickerStyle(.segmented)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Bitrate:")
                        .font(.caption.bold())
                    Picker("Quality", selection: $controller.vlogQuality) {
                        ForEach(VlogQualityTier.allCases) { q in
                            Text(q.displayName).tag(q)
                        }
                    }
                    .pickerStyle(.segmented)
                }
            }
            .disabled(controller.isRecordingVlog)

            // Stabilization selector (auto-adapts cleanly on XS Max for 4K60 vs 4K30/1080p)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Chống rung cầm tay:")
                        .font(.caption.bold())
                    Spacer()
                    Text("Thực tế: \(controller.activeStabilizationText)")
                        .font(.caption2)
                        .foregroundColor(.cyan)
                }
                Picker("Stabilization", selection: Binding(
                    get: { controller.vlogStabilization },
                    set: { controller.setVlogStabilization($0) }
                )) {
                    ForEach(StabilizationOption.allCases) { s in
                        Text(s.displayName).tag(s)
                    }
                }
                .pickerStyle(.segmented)
            }
            .disabled(controller.isRecordingVlog)

            // Video HDR (Extended Dynamic Range <=30fps on XS Max) + Self-Timer Countdown
            HStack(spacing: 12) {
                Toggle(isOn: Binding(
                    get: { controller.vlogVideoHDR },
                    set: { controller.setVlogVideoHDR($0) }
                )) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Video HDR (≤30fps)")
                            .font(.caption.bold())
                        Text("Chống cháy sáng bầu trời")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
                .toggleStyle(.switch)
                .disabled(controller.isRecordingVlog)
            }

            HStack {
                Text("Hẹn giờ quay:")
                    .font(.caption.bold())
                Picker("Timer", selection: $controller.vlogCountdownSeconds) {
                    Text("Tắt").tag(0)
                    Text("3 giây").tag(3)
                    Text("5 giây").tag(5)
                }
                .pickerStyle(.segmented)
            }
            .disabled(controller.isRecordingVlog)

            let targetMbps = Double(controller.vlogQuality.targetBitrate(
                resolution: controller.vlogResolution,
                fps: controller.vlogFPS,
                codec: controller.vlogCodec
            )) / 1_000_000.0
            Text(String(format: "Mục tiêu ghi: ~%.0f Mbps video + 256 kbps AAC 48kHz • Tự lưu vào Thư viện Ảnh (.mov)", targetMbps))
                .font(.caption2)
                .foregroundColor(.secondary)
        }
    }

    private var streamControlDrawer: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Chất lượng luồng Webcam PC & Kết nối")
                .font(.subheadline.bold())

            HStack(spacing: 8) {
                streamPresetButton("720p 30", res: .p720, fps: 30)
                streamPresetButton("720p 60", res: .p720, fps: 60)
                streamPresetButton("1080p 30", res: .p1080, fps: 30)
                streamPresetButton("1080p 60", res: .p1080, fps: 60)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("Bitrate H.264: \(String(format: "%.1f Mbps", controller.bitrateMbps))")
                    .font(.caption.bold())
                Slider(
                    value: Binding(
                        get: { controller.bitrateMbps },
                        set: { controller.setBitrate($0) }
                    ),
                    in: 2.0...12.0,
                    step: 0.5
                )
            }

            Toggle(isOn: Binding(
                get: { controller.pipAutoEnabled },
                set: { controller.setPiPAutoEnabled($0) }
            )) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Tự bật PiP khi chuyển sang app khác")
                        .font(.caption.bold())
                    Text(controller.multitaskingCameraReady
                         ? "Multitasking Camera: Sẵn sàng ✓ (TrollStore)"
                         : "Thu nhỏ cửa sổ PiP giữ Webcam khi thoát app")
                        .font(.caption2)
                        .foregroundColor(controller.multitaskingCameraReady ? .green : .secondary)
                }
            }
            .toggleStyle(.switch)

            VStack(alignment: .leading, spacing: 4) {
                Text("Trạng thái: \(controller.peerDescription)")
                    .font(.caption.bold())
                Text("• Qua USB: Cắm cáp Lightning vào PC và bấm Kết nối USB trên PC Receiver.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Text("• Qua Wi-Fi: Nhập \(controller.wifiIP):\(StreamConstants.tcpPort) trên PC.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            .padding(10)
            .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    // MARK: - Pro Vlog Visual Overlays

    private var ruleOfThirdsOverlay: some View {
        GeometryReader { geo in
            Path { path in
                let w = geo.size.width
                let h = geo.size.height
                path.move(to: CGPoint(x: w / 3, y: 0))
                path.addLine(to: CGPoint(x: w / 3, y: h))
                path.move(to: CGPoint(x: 2 * w / 3, y: 0))
                path.addLine(to: CGPoint(x: 2 * w / 3, y: h))
                path.move(to: CGPoint(x: 0, y: h / 3))
                path.addLine(to: CGPoint(x: w, y: h / 3))
                path.move(to: CGPoint(x: 0, y: 2 * h / 3))
                path.addLine(to: CGPoint(x: w, y: 2 * h / 3))
            }
            .stroke(Color.white.opacity(0.28), lineWidth: 0.8)
        }
    }

    // MARK: - Gaming Audio-Only Dashboard (Camera OFF, Lock-Screen Ready!)

    private var micOnlyDashboard: some View {
        VStack(spacing: 16) {
            Spacer()

            ZStack {
                Circle()
                    .fill((controller.micMuted ? Color.red : Color.green).opacity(0.14))
                    .frame(width: 112, height: 112)
                Circle()
                    .stroke((controller.micMuted ? Color.red : Color.green).opacity(0.55), lineWidth: 2)
                    .frame(width: 112, height: 112)
                Image(systemName: controller.micMuted ? "mic.slash.fill" : "mic.fill")
                    .font(.system(size: 46))
                    .foregroundColor(controller.micMuted ? .red : .green)
            }

            VStack(spacing: 4) {
                Text("CHẾ ĐỘ CHỈ MICRO CHƠI GAME")
                    .font(.headline.bold())
                    .foregroundColor(.white)
                Text("Camera đã tắt hoàn toàn • \(controller.activeMicName) (\(controller.activeMicOrientation))")
                    .font(.caption)
                    .foregroundColor(.green)
            }

            // Large live VU Meter
            VStack(spacing: 6) {
                vuMeterBar(levelDB: controller.micLevelDB, peakDB: controller.micPeakDB)
                    .frame(height: 16)
                HStack {
                    Text(String(format: "Âm lượng: %.0f dB", controller.micLevelDB))
                        .font(.caption2.monospacedDigit())
                        .foregroundColor(.secondary)
                    Spacer()
                    Text(String(format: "Gain: %+.0f dB", controller.micGainDB))
                        .font(.caption2.monospacedDigit())
                        .foregroundColor(.cyan)
                }
            }
            .frame(maxWidth: 300)

            // Quick 1-tap Mic Dưới / Mic Sau / Mute controls
            HStack(spacing: 10) {
                Button("Mic Dưới") {
                    controller.selectMicSource(id: nil)
                }
                .font(.caption.bold())
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(controller.activeMicOrientation.contains("Bottom") ? Color.green : Color.white.opacity(0.12))
                .foregroundColor(.white)
                .clipShape(Capsule())

                Button("Mic Sau") {
                    controller.selectBackMic()
                }
                .font(.caption.bold())
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(controller.activeMicOrientation.contains("Back") ? Color.green : Color.white.opacity(0.12))
                .foregroundColor(.white)
                .clipShape(Capsule())

                Button(controller.micMuted ? "Bật tiếng" : "Tắt tiếng") {
                    controller.toggleMicMute()
                }
                .font(.caption.bold())
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(controller.micMuted ? Color.red : Color.white.opacity(0.16))
                .foregroundColor(.white)
                .clipShape(Capsule())
            }

            // Lock-screen reassurance banner
            HStack(spacing: 8) {
                Image(systemName: "lock.fill")
                    .foregroundColor(.cyan)
                Text("Bạn có thể bấm nút nguồn KHÓA TẮT MÀN HÌNH ngay bây giờ — micro vẫn chạy ngầm liên tục qua USB & Wi-Fi!")
                    .font(.caption2)
                    .foregroundColor(.white.opacity(0.85))
                    .multilineTextAlignment(.leading)
            }
            .padding(12)
            .frame(maxWidth: 330)
            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.cyan.opacity(0.35), lineWidth: 1))

            Spacer()
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
    }

    // MARK: - Helpers

    private func vlogPresetButton(_ title: String, res: VideoResolution, fps: Int) -> some View {
        let isSelected = (controller.vlogResolution == res && controller.vlogFPS == fps)
        return Button(title) {
            controller.setVlogResolutionAndFPS(resolution: res, fps: fps)
        }
        .font(.caption.bold())
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(isSelected ? Color.red : Color.black.opacity(0.45))
        .foregroundColor(.white)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func streamPresetButton(_ title: String, res: VideoResolution, fps: Int) -> some View {
        let isSelected = (controller.resolution == res && controller.targetFPS == fps)
        return Button(title) {
            controller.setResolutionAndFPS(resolution: res, fps: fps)
        }
        .font(.caption.bold())
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(isSelected ? Color.accentColor : Color.black.opacity(0.45))
        .foregroundColor(.white)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func showFocusReticle(at pt: CGPoint) {
        focusReticlePoint = pt
        focusHideTask?.cancel()
        focusHideTask = Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if !Task.isCancelled {
                withAnimation { focusReticlePoint = nil }
            }
        }
    }

    private func lensShortTitle(_ lens: CameraLens) -> String {
        switch lens {
        case .front: return "Trước"
        case .backWide: return "Sau 1x"
        case .backTele: return "Sau 2x"
        }
    }

    private func shortMicBadge(_ ori: String) -> String {
        if ori.contains("Bottom") { return "Mic Dưới" }
        if ori.contains("Back") { return "Mic Sau" }
        if ori.contains("Front") { return "Mic Trước!" }
        return ori
    }

    private func micBadgeColor(_ ori: String) -> Color {
        if ori.contains("Bottom") || ori.contains("Back") { return .green }
        return .yellow
    }

    private func formatDuration(_ sec: Double) -> String {
        let total = max(0, Int(sec))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%02d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    private func vuMeterBar(levelDB: Float, peakDB: Float) -> some View {
        GeometryReader { geo in
            let normalized = CGFloat(max(0.0, min(1.0, (levelDB + 60.0) / 60.0)))
            let peakNorm = CGFloat(max(0.0, min(1.0, (peakDB + 60.0) / 60.0)))
            let fillColor: Color = levelDB > -6 ? .red : (levelDB > -18 ? .yellow : .green)

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.18))
                Capsule()
                    .fill(fillColor)
                    .frame(width: geo.size.width * normalized)
                Rectangle()
                    .fill(Color.white.opacity(0.85))
                    .frame(width: 2)
                    .offset(x: max(0, geo.size.width * peakNorm - 2))
            }
        }
    }
}

/// Pitch-black OLED blackout overlay with 0% brightness and an anti-accidental-touch
/// 3-second hold-to-unlock padlock in the center (all stray touches/grabs are ignored).
private struct OLEDBlackoutOverlayView: View {
    let isConnected: Bool
    let statusLine: String
    let onUnlock: () -> Void

    private let deadZoneSeconds: Double = 0.4
    private let requiredHoldSeconds: Double = 3.0

    @State private var isPressingPadlock: Bool = false
    @State private var holdElapsed: Double = 0.0
    @State private var holdTimer: Timer? = nil

    private var visualProgress: Double {
        guard holdElapsed > deadZoneSeconds else { return 0.0 }
        return min(1.0, (holdElapsed - deadZoneSeconds) / (requiredHoldSeconds - deadZoneSeconds))
    }

    var body: some View {
        ZStack {
            // Absorb every stray touch/grab anywhere else on the screen silently
            Color.black
                .ignoresSafeArea()
                .contentShape(Rectangle())

            VStack(spacing: 18) {
                VStack(spacing: 6) {
                    Circle()
                        .fill(isConnected ? Color.green.opacity(0.25) : Color.orange.opacity(0.25))
                        .frame(width: 7, height: 7)
                    Text("TẮT MÀN HÌNH OLED (ĐANG STREAM)")
                        .font(.caption2.monospaced())
                        .foregroundColor(Color.white.opacity(0.16))
                    Text(statusLine)
                        .font(.caption2.monospacedDigit())
                        .foregroundColor(Color.white.opacity(0.13))
                }

                // Dedicated small center padlock target: must hold steadily for 3.0 seconds
                ZStack {
                    Circle()
                        .stroke(Color.white.opacity(visualProgress > 0 ? 0.22 : 0.10), lineWidth: 2)
                        .frame(width: 82, height: 82)

                    if visualProgress > 0 {
                        Circle()
                            .trim(from: 0, to: visualProgress)
                            .stroke(Color.yellow.opacity(0.75), style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                            .frame(width: 82, height: 82)
                            .rotationEffect(.degrees(-90))
                    }

                    VStack(spacing: 4) {
                        Image(systemName: visualProgress > 0 ? "lock.open.fill" : "lock.fill")
                            .font(.system(size: 20))
                            .foregroundColor(visualProgress > 0 ? Color.yellow.opacity(0.8) : Color.white.opacity(0.18))
                        if visualProgress > 0 {
                            let remain = max(0.0, requiredHoldSeconds - holdElapsed)
                            Text(String(format: "%.1fs", remain))
                                .font(.caption2.monospacedDigit().bold())
                                .foregroundColor(Color.yellow.opacity(0.8))
                        }
                    }
                }
                .contentShape(Circle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            // Cancel immediately if finger slides off the padlock while adjusting phone
                            let dist = hypot(value.translation.width, value.translation.height)
                            if dist > 55 {
                                cancelHold()
                                return
                            }
                            if !isPressingPadlock {
                                beginHold()
                            }
                        }
                        .onEnded { _ in
                            cancelHold()
                        }
                )

                Text(visualProgress > 0 ? "Tiếp tục giữ yên để mở màn hình..." : "Giữ lì biểu tượng khóa 3 giây (hoặc bấm trên PC) để mở lại")
                    .font(.caption2)
                    .foregroundColor(visualProgress > 0 ? Color.yellow.opacity(0.65) : Color.white.opacity(0.14))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
            }
        }
        .onDisappear {
            cancelHold()
        }
    }

    private func beginHold() {
        isPressingPadlock = true
        holdElapsed = 0.0
        holdTimer?.invalidate()
        let start = Date()
        holdTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { timer in
            let elapsed = Date().timeIntervalSince(start)
            holdElapsed = elapsed
            if elapsed >= requiredHoldSeconds {
                timer.invalidate()
                holdTimer = nil
                isPressingPadlock = false
                holdElapsed = 0.0
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                onUnlock()
            }
        }
    }

    private func cancelHold() {
        isPressingPadlock = false
        holdElapsed = 0.0
        holdTimer?.invalidate()
        holdTimer = nil
    }
}

/// Separate lightweight view observing HorizonLevelMonitor directly so 30Hz tilt updates
/// never force a full ContentView redraw during 4K60 recording.
private struct HorizonLevelOverlayView: View {
    @ObservedObject var monitor: HorizonLevelMonitor

    var body: some View {
        ZStack {
            HStack(spacing: 94) {
                Rectangle().fill(Color.white.opacity(0.55)).frame(width: 14, height: 1.5)
                Rectangle().fill(Color.white.opacity(0.55)).frame(width: 14, height: 1.5)
            }
            Rectangle()
                .fill(monitor.isLevel ? Color.green : Color.yellow.opacity(0.85))
                .frame(width: 84, height: monitor.isLevel ? 2.5 : 1.5)
                .rotationEffect(.degrees(monitor.tiltDegrees))
        }
    }
}

/// Instant in-app video review player so you can verify video quality & bottom/back mic audio immediately.
private struct VlogClipPlayerSheet: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?

    var body: some View {
        NavigationView {
            ZStack {
                Color.black.ignoresSafeArea()
                if let player {
                    VideoPlayer(player: player)
                        .ignoresSafeArea(edges: .bottom)
                }
            }
            .navigationTitle("Xem lại Vlog vừa quay")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Đóng") {
                        player?.pause()
                        dismiss()
                    }
                }
            }
            .onAppear {
                let p = AVPlayer(url: url)
                self.player = p
                p.play()
            }
            .onDisappear {
                player?.pause()
            }
        }
        .preferredColorScheme(.dark)
    }
}
