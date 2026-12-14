import SwiftUI

struct ContentView: View {
    @StateObject private var controller = AppController()
    @State private var activeDrawer: ControlDrawer? = nil

    enum ControlDrawer: String, Identifiable {
        case camera
        case mic
        case stream

        var id: String { rawValue }
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if controller.blackoutMode {
                oledBlackoutOverlay
            } else {
                mainInterface
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(controller.blackoutMode)
        .onAppear {
            controller.startIfNeeded()
        }
    }

    // MARK: - Main Interface

    private var mainInterface: some View {
        ZStack {
            if controller.permissionsGranted {
                CameraPreviewView(session: controller.cameraEngine.session) { pt in
                    controller.tapToFocus(normalizedPoint: pt)
                }
                .ignoresSafeArea()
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

            VStack(spacing: 0) {
                topStatusBar
                    .padding(.horizontal, 12)
                    .padding(.top, 8)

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
    }

    // MARK: - Top Telemetry & Mic Status Bar

    private var topStatusBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                // Connection badge
                HStack(spacing: 6) {
                    Circle()
                        .fill(controller.isConnected ? Color.green : Color.orange)
                        .frame(width: 9, height: 9)
                    Text(controller.isConnected ? controller.connectionKind : "Chờ PC")
                        .font(.caption.bold())
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.ultraThinMaterial, in: Capsule())

                // Stream stats
                Text("\(controller.resolution.rawValue) \(Int(controller.actualFPS))/\(controller.targetFPS)fps • \(String(format: "%.1f", controller.actualBitrateMbps)) Mbps")
                    .font(.caption2.monospacedDigit())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(.ultraThinMaterial, in: Capsule())

                Spacer()

                // Thermal + Battery
                HStack(spacing: 6) {
                    Text(controller.thermalLabel)
                        .font(.caption2.bold())
                        .foregroundColor(controller.thermalLabel == "Mát" ? .green : .orange)
                    HStack(spacing: 2) {
                        Image(systemName: controller.batteryCharging ? "battery.100.bolt" : "battery.75")
                        Text("\(controller.batteryPercent)%")
                    }
                    .font(.caption2.monospacedDigit())
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(.ultraThinMaterial, in: Capsule())
            }

            // Second row: Wi-Fi IP + TCP Ready Status + Live Bottom Mic Indicator + VU Bar
            HStack(spacing: 8) {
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

                Spacer()

                HStack(spacing: 6) {
                    Image(systemName: controller.micMuted ? "mic.slash.fill" : "mic.fill")
                        .font(.caption2)
                        .foregroundColor(controller.micMuted ? .red : .green)
                    Text(controller.activeMicOrientation)
                        .font(.caption2.bold())
                        .foregroundColor(controller.activeMicOrientation.contains("Bottom") ? .green : .yellow)
                        .lineLimit(1)
                    vuMeterBar(levelDB: controller.micLevelDB, peakDB: controller.micPeakDB)
                        .frame(width: 58, height: 8)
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
        HStack(spacing: 10) {
            // Quick lens buttons
            ForEach(CameraLens.allCases) { lens in
                if lens != .backTele || controller.hasTelephoto {
                    Button {
                        controller.selectLens(lens)
                    } label: {
                        Text(lensShortTitle(lens))
                            .font(.caption.bold())
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(controller.selectedLens == lens ? Color.accentColor : Color.black.opacity(0.65))
                            .foregroundColor(.white)
                            .clipShape(Capsule())
                    }
                }
            }

            Spacer()

            // Drawer toggles
            drawerButton(icon: "mic.fill", label: "Mic", drawer: .mic, badgeColor: controller.micMuted ? .red : .green)
            drawerButton(icon: "camera.aperture", label: "Cam", drawer: .camera, badgeColor: nil)
            drawerButton(icon: "dot.radiowaves.left.and.right", label: "Luồng", drawer: .stream, badgeColor: nil)

            // OLED Blackout button (saves heat & battery on iPhone XS Max OLED)
            Button {
                activeDrawer = nil
                controller.toggleBlackout()
            } label: {
                VStack(spacing: 2) {
                    Image(systemName: "moon.fill")
                        .font(.system(size: 16))
                    Text("Tắt màn")
                        .font(.system(size: 9, weight: .semibold))
                }
                .frame(width: 48, height: 42)
                .background(Color.black.opacity(0.75))
                .foregroundColor(.yellow)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.yellow.opacity(0.45), lineWidth: 1))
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
            .frame(width: 46, height: 42)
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
                case .stream:
                    streamControlDrawer
                }
            }
            .padding(14)
        }
        .frame(maxHeight: 310)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.white.opacity(0.15), lineWidth: 1)
        )
    }

    private var micControlDrawer: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Cấu hình Micro (Ép Mic Chân Sạc)", systemImage: "mic.badge.plus")
                    .font(.subheadline.bold())
                Spacer()
                Button(controller.micMuted ? "Bật tiếng" : "Tắt tiếng") {
                    controller.toggleMicMute()
                }
                .font(.caption.bold())
                .buttonStyle(.borderedProminent)
                .tint(controller.micMuted ? .red : .green)
            }

            // Active mic confirmation box
            VStack(alignment: .leading, spacing: 4) {
                Text("Đang thu: \(controller.activeMicName) • Hướng: \(controller.activeMicOrientation)")
                    .font(.caption.bold())
                    .foregroundColor(controller.activeMicOrientation.contains("Bottom") ? .green : .yellow)
                Text("Vị trí: \(controller.activeMicLocation) — \(controller.audioStatusNote)")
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

            // Gain slider
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Tăng âm lượng (Gain): \(String(format: "%+.1f dB", controller.micGainDB))")
                        .font(.caption.bold())
                    Spacer()
                    Button("Reset 0 dB") {
                        controller.setMicGain(0)
                    }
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

            // Physical data sources list (diagnostic & manual override)
            if !controller.availableMics.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Danh sách Micro vật lý trên iPhone:")
                            .font(.caption.bold())
                        Spacer()
                        Button("Khóa tự động Mic Dưới") {
                            controller.selectMicSource(id: nil)
                        }
                        .font(.caption2.bold())
                    }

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
                            .padding(8)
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
            Text("Điều khiển Camera & Góc quay")
                .font(.subheadline.bold())

            // Orientation buttons (super useful when rotating iPhone so charging port points to mouth)
            VStack(alignment: .leading, spacing: 4) {
                Text("Hướng video (xoay theo chiều chân sạc hướng về miệng):")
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
                    }
                }
            }

            // Quick toggles
            HStack(spacing: 8) {
                Button {
                    controller.toggleMirror()
                } label: {
                    Label(controller.mirrored ? "Đang lật gương" : "Lật gương", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                        .font(.caption.bold())
                }
                .buttonStyle(.borderedProminent)
                .tint(controller.mirrored ? .blue : .gray)

                Button {
                    controller.toggleAFAELock()
                } label: {
                    Label(controller.afAeLocked ? "Đã khóa AF/AE" : "Khóa AF/AE", systemImage: controller.afAeLocked ? "lock.fill" : "lock.open")
                        .font(.caption.bold())
                }
                .buttonStyle(.borderedProminent)
                .tint(controller.afAeLocked ? .orange : .gray)
            }

            // Exposure slider
            VStack(alignment: .leading, spacing: 2) {
                Text("Bù sáng (EV): \(String(format: "%+.1f", controller.exposureBias))")
                    .font(.caption)
                Slider(
                    value: Binding(
                        get: { Double(controller.exposureBias) },
                        set: { controller.setExposureBias(Float($0)) }
                    ),
                    in: -2.0...2.0,
                    step: 0.1
                )
            }

            // Zoom slider
            VStack(alignment: .leading, spacing: 2) {
                Text("Zoom số: \(String(format: "%.1fx", controller.zoomFactor))")
                    .font(.caption)
                Slider(
                    value: Binding(
                        get: { Double(controller.zoomFactor) },
                        set: { controller.setZoom(Float($0)) }
                    ),
                    in: 1.0...4.0,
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

    private var streamControlDrawer: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Chất lượng luồng & Kết nối PC")
                .font(.subheadline.bold())

            // Resolution & FPS presets
            HStack(spacing: 8) {
                presetButton("720p 30", res: .p720, fps: 30)
                presetButton("720p 60", res: .p720, fps: 60)
                presetButton("1080p 30", res: .p1080, fps: 30)
                presetButton("1080p 60", res: .p1080, fps: 60)
            }

            // Bitrate slider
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

            // Connection details
            VStack(alignment: .leading, spacing: 4) {
                Text("Trạng thái: \(controller.peerDescription)")
                    .font(.caption.bold())
                Text("• Qua USB: Cắm cáp Lightning vào PC và bấm Kết nối USB trên PC Receiver.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Text("• Qua Wi-Fi: Nhập \(controller.wifiIP):\(StreamConstants.tcpPort) trên PC (hoặc chọn tự động).")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            .padding(10)
            .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func presetButton(_ title: String, res: VideoResolution, fps: Int) -> some View {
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

    // MARK: - OLED Blackout Overlay

    private var oledBlackoutOverlay: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 10) {
                Circle()
                    .fill(controller.isConnected ? Color.green.opacity(0.35) : Color.orange.opacity(0.35))
                    .frame(width: 8, height: 8)
                Text("CHẾ ĐỘ TẮT MÀN HÌNH OLED (ĐANG STREAM)")
                    .font(.caption2.monospaced())
                    .foregroundColor(Color.white.opacity(0.22))
                Text("\(controller.resolution.rawValue) \(Int(controller.actualFPS))fps • Mic: \(controller.activeMicOrientation) • Pin \(controller.batteryPercent)%")
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(Color.white.opacity(0.18))
                Text("Chạm 2 lần vào màn hình để bật lại giao diện")
                    .font(.caption2)
                    .foregroundColor(Color.white.opacity(0.16))
                    .padding(.top, 8)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            controller.toggleBlackout()
        }
    }

    // MARK: - Helpers

    private func lensShortTitle(_ lens: CameraLens) -> String {
        switch lens {
        case .front: return "Trước"
        case .backWide: return "Sau 1x"
        case .backTele: return "Sau 2x"
        }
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
