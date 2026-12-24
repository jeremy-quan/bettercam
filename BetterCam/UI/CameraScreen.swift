import SwiftUI

struct CameraScreen: View {
    @StateObject private var model = CameraModel()
    @Environment(\.scenePhase) private var scenePhase
    @State private var showsViewer = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            switch model.access {
            case .unknown: EmptyView()
            case .denied: PermissionView()
            case .granted: camera
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(model.isRecording)
        .persistentSystemOverlays(model.isRecording ? .hidden : .automatic)
        .task { await model.start() }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background: model.enteredBackground()
            case .active: model.becameActive()
            default: break
            }
        }
        .fullScreenCover(isPresented: $showsViewer, onDismiss: { Task { await model.refreshThumbnail() } }) {
            MediaViewer()
        }
    }

    private var camera: some View {
        GeometryReader { proxy in
            let frame = viewfinderFrame(in: proxy.size)
            ZStack(alignment: .topLeading) {
                viewfinder
                    .frame(width: frame.width, height: frame.height)
                    .clipShape(RoundedRectangle(cornerRadius: model.mode.isMovie ? 28 : 0, style: .continuous))
                    .offset(x: frame.minX, y: frame.minY)
                    .animation(.snappy, value: frame)

                VStack(spacing: 0) {
                    TopBar(model: model)
                    Spacer(minLength: 0)
                    if let toast = model.toast {
                        Text(toast)
                            .font(.footnote.weight(.medium))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16).padding(.vertical, 10)
                            .glassEffect(.regular, in: .rect(cornerRadius: 20))
                            .padding(.horizontal, 24).padding(.bottom, 12)
                            .transition(.opacity)
                            .accessibilityIdentifier("toast")
                    }
                    if model.showsSettings {
                        SettingsPanel(model: model)
                            .padding(.horizontal, 12)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    } else {
                        // Sits inside the picture, just above its lower edge.
                        ZoomControl(model: model).padding(.bottom, model.mode.isMovie ? 14 : 46)
                        ShutterRow(model: model).padding(.bottom, 14)
                        BottomRow(model: model) { showsViewer = true }
                    }
                }
                .padding(.bottom, 6)

                if let countdown = model.countdown {
                    Text("\(countdown)")
                        .font(.system(size: 150, weight: .light, design: .rounded))
                        .rotationEffect(.degrees(model.iconRotation))
                        .contentTransition(.numericText(countsDown: true))
                        .shadow(radius: 12)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .allowsHitTesting(false)
                        .accessibilityIdentifier("countdown")
                }
                // Read by the automated tests.
                Text(model.lastResult)
                    .font(.system(size: 1)).opacity(0.011)
                    .accessibilityIdentifier("lastResult")
                    .accessibilityHidden(!ProcessInfo.processInfo.arguments.contains("-uiTesting"))
                    .allowsHitTesting(false)
            }
        }
    }

    private var viewfinder: some View {
        ZStack {
            PreviewContainer(view: model.camera.previewView)
            if model.showsGrid { GridLines().allowsHitTesting(false) }
            if let focus = model.focus {
                FocusSquare(mark: focus, exposure: model.exposure).id(focus.id)
            }
            if model.shutterBlink { Color.black.allowsHitTesting(false) }
            if let message = model.blockedMessage {
                VStack(spacing: 12) {
                    Image(systemName: "video.slash").font(.largeTitle)
                    Text(message).font(.callout).multilineTextAlignment(.center)
                }
                .padding(32)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.black.opacity(0.7))
            }
        }
    }

    /// Video fills 9:16. Photos use the chosen shape and sit slightly above the middle.
    private func viewfinderFrame(in size: CGSize) -> CGRect {
        let ratio: CGFloat = model.mode.isMovie ? 16 / 9 : (model.mode == .photo ? model.aspect.ratio : 4 / 3)
        let height = min(size.width * ratio, size.height)
        let y: CGFloat
        if model.mode.isMovie || ratio > 1.5 {
            y = 0
        } else {
            // Square photos stay centred where the 4:3 picture would be.
            let standard = min(size.width * 4 / 3, size.height)
            y = max(0, min(56, size.height - standard)) + (standard - height) / 2
        }
        return CGRect(x: 0, y: y, width: size.width, height: height)
    }
}

// MARK: - Top

private struct TopBar: View {
    @ObservedObject var model: CameraModel

    var body: some View {
        ZStack {
            if model.isRecording || model.recording == .saving {
                Text(TimeFormat.recording(model.elapsed))
                    .font(.system(size: 19, weight: .medium).monospacedDigit())
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(model.recording == .recording ? Color.red : Color.black.opacity(0.4),
                                in: .rect(cornerRadius: 7))
                    .accessibilityIdentifier("recordingTime")
            } else if model.capturingLive > 0 {
                Text("LIVE").font(.caption.weight(.semibold))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .foregroundStyle(.black)
                    .background(.yellow, in: .rect(cornerRadius: 4))
            } else if model.focus?.locked == true {
                Text("AE/AF LOCK").font(.caption.weight(.semibold))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .foregroundStyle(.black)
                    .background(.yellow, in: .rect(cornerRadius: 4))
                    .accessibilityIdentifier("focusLock")
            }
            HStack {
                leading
                Spacer()
                if !model.isBusy { trailing }
            }
        }
        .frame(height: 44)
        .padding(.horizontal, 16)
    }

    @ViewBuilder private var leading: some View {
        if model.mode.isMovie {
            if model.capabilities.hasTorch {
                RoundButton(symbol: model.torch ? "bolt.fill" : "bolt.slash.fill", active: model.torch,
                            rotation: model.iconRotation, label: "Light", id: "torch") { model.torch.toggle() }
            }
        } else if model.capabilities.hasFlash, !model.isBusy {
            RoundButton(symbol: model.flash.symbol, active: model.flash == .on, rotation: model.iconRotation,
                        label: "Flash \(model.flash.title)", id: "flash") {
                let all = FlashSetting.allCases
                model.flash = all[(all.firstIndex(of: model.flash)! + 1) % all.count]
            }
        }
    }

    private var trailing: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                if model.mode == .photo, model.capabilities.supportsLivePhoto {
                    RoundButton(symbol: model.liveIsOn ? "livephoto" : "livephoto.slash", active: model.liveIsOn,
                                rotation: model.iconRotation, label: "Live Photo", id: "live") {
                        if model.aspect != .fourThree {
                            model.show("Live Photo works with the 4:3 shape.")
                        } else {
                            model.livePhoto.toggle()
                            model.applySettings()
                        }
                    }
                }
                if model.mode == .video {
                    Button {
                        let all = model.capabilities.videoQualities
                        let index = all.firstIndex(of: model.quality) ?? 0
                        model.quality = all[(index + 1) % all.count]
                        model.applySettings()
                    } label: {
                        Text(model.quality.title)
                            .font(.system(size: 13, weight: .semibold))
                            .padding(.horizontal, 12).frame(height: 36)
                            .contentShape(.capsule)
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .disabled(model.capabilities.videoQualities.count < 2)
                    .accessibilityIdentifier("quality")
                } else if model.mode == .sloMo {
                    Text("HD · \(model.capabilities.sloMoFrameRate)")
                        .font(.system(size: 13, weight: .semibold))
                        .padding(.horizontal, 12).frame(height: 36)
                        .glassEffect(.regular, in: .capsule)
                }
                RoundButton(symbol: "circle.grid.3x3.fill", active: model.showsSettings, rotation: 0,
                            label: "Settings", id: "settings") {
                    withAnimation(.snappy) { model.showsSettings.toggle() }
                }
            }
        }
    }
}

struct RoundButton: View {
    let symbol: String
    var active = false
    var rotation: Double = 0
    let label: String
    let id: String
    var size: CGFloat = 36
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(active ? Color.yellow : Color.white)
                .rotationEffect(.degrees(rotation))
                .frame(width: size, height: size)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }
}

// MARK: - Bottom

private struct ShutterRow: View {
    @ObservedObject var model: CameraModel

    var body: some View {
        HStack {
            Group {
                if model.isRecording, model.mode.canPause {
                    RoundButton(symbol: model.recording == .paused ? "record.circle" : "pause.fill",
                                active: false, rotation: model.iconRotation,
                                label: model.recording == .paused ? "Resume" : "Pause", id: "pause", size: 50) {
                        model.togglePause()
                    }
                } else {
                    Color.clear
                }
            }
            .frame(width: 56, height: 56)
            Spacer()
            ShutterButton(model: model)
            Spacer()
            Group {
                if model.recording == .recording, model.mode == .video {
                    Button { model.takeStill() } label: {
                        Circle().fill(.white).padding(5)
                            .overlay(Circle().strokeBorder(.white, lineWidth: 2))
                            .frame(width: 50, height: 50)
                    }
                    .accessibilityLabel("Take photo")
                    .accessibilityIdentifier("still")
                } else {
                    Color.clear
                }
            }
            .frame(width: 56, height: 56)
        }
        .padding(.horizontal, 28)
    }
}

private struct ShutterButton: View {
    @ObservedObject var model: CameraModel

    var body: some View {
        Button { model.shutter() } label: {
            ZStack {
                Circle().fill(.clear).glassEffect(.clear, in: .circle)
                Circle().strokeBorder(.white.opacity(0.85), lineWidth: 3)
                RoundedRectangle(cornerRadius: model.isRecording ? 8 : 33, style: .continuous)
                    .fill(model.mode.isMovie ? Color.red : Color.white)
                    .frame(width: model.isRecording ? 32 : 64, height: model.isRecording ? 32 : 64)
                    .animation(.snappy(duration: 0.25), value: model.isRecording)
                if model.recording == .saving { ProgressView().tint(.white) }
            }
            .frame(width: 78, height: 78)
        }
        .buttonStyle(ShutterStyle())
        .disabled(!model.isReady || model.recording == .saving || model.recording == .starting)
        .accessibilityLabel(model.isRecording ? "Stop" : model.mode.isMovie ? "Record" : "Take photo")
        .accessibilityIdentifier("shutter")
    }
}

private struct ShutterStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.93 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private struct BottomRow: View {
    @ObservedObject var model: CameraModel
    let openViewer: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: openViewer) {
                ZStack {
                    if let image = model.thumbnail {
                        Image(uiImage: image).resizable().scaledToFill()
                    } else {
                        Color.white.opacity(0.12)
                    }
                }
                .frame(width: 50, height: 50)
                .clipShape(.circle)
                .rotationEffect(.degrees(model.iconRotation))
            }
            .opacity(model.isRecording ? 0 : 1)
            .disabled(model.isBusy)
            .accessibilityLabel("Last photo or video")
            .accessibilityIdentifier("thumbnail")

            ModeSwitcher(model: model)
                .opacity(model.isBusy ? 0 : 1)
                .allowsHitTesting(!model.isBusy)
                .frame(maxWidth: .infinity)

            // Stays available while recording: this is the reason the app exists.
            RoundButton(symbol: "arrow.triangle.2.circlepath", rotation: model.iconRotation,
                        label: "Flip camera", id: "flip", size: 50) { model.flip() }
                .opacity(model.canFlip ? 1 : 0.35)
                .disabled(!model.canFlip)
        }
        .padding(.horizontal, 20)
        .animation(.easeInOut(duration: 0.2), value: model.isBusy)
    }
}

/// Shows two modes at rest and slides to reveal the others.
private struct ModeSwitcher: View {
    @ObservedObject var model: CameraModel
    @Namespace private var selection

    var body: some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(CaptureMode.allCases) { mode in
                        Button {
                            if mode == model.mode {
                                withAnimation(.snappy) { model.showsSettings = true }
                            } else {
                                model.select(mode)
                            }
                        } label: {
                            Text(mode.title)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(mode == model.mode ? Color.yellow : .white)
                                .fixedSize()
                                .frame(width: 92, height: 40)
                                .background {
                                    if mode == model.mode {
                                        Capsule().fill(.white.opacity(0.18))
                                            .matchedGeometryEffect(id: "selected", in: selection)
                                    }
                                }
                                .contentShape(.capsule)
                        }
                        .buttonStyle(.plain)
                        .id(mode)
                        .accessibilityIdentifier("mode-\(mode.rawValue)")
                        .accessibilityAddTraits(mode == model.mode ? .isSelected : [])
                    }
                }
                .padding(4)
            }
            .frame(width: 192, height: 48)
            .clipShape(.capsule)
            .glassEffect(.regular, in: .capsule)
            .onAppear { reveal(model.mode, with: reader) }
            .onChange(of: model.mode) { _, mode in
                withAnimation(.snappy) { reveal(mode, with: reader) }
            }
        }
    }

    /// Keeps Video and Photo side by side at rest, as Apple's Camera does.
    private func reveal(_ mode: CaptureMode, with reader: ScrollViewProxy) {
        switch mode {
        case .video, .photo: reader.scrollTo(CaptureMode.video, anchor: .leading)
        case .portrait: reader.scrollTo(mode, anchor: .trailing)
        case .timeLapse, .sloMo: reader.scrollTo(mode, anchor: .leading)
        }
    }
}

// MARK: - Zoom

private struct ZoomControl: View {
    @ObservedObject var model: CameraModel
    @State private var dragStart: CGFloat?

    var body: some View {
        let lenses = model.capabilities.lenses
        let selected = ZoomMath.selectedLens(for: model.zoom, in: lenses)
        VStack(spacing: 8) {
            if dragStart != nil {
                ZoomDial(zoom: model.zoom, range: model.capabilities.minZoom...max(model.capabilities.maxZoom, model.capabilities.minZoom + 0.01))
                    .transition(.opacity)
            }
            if lenses.count > 1 || model.zoom > 1.05 {
                HStack(spacing: 8) {
                    ForEach(lenses) { lens in
                        let isSelected = lens == selected
                        Button { model.choose(lens) } label: {
                            Text(isSelected ? ZoomMath.label(model.zoom) + "×" : lens.label)
                                .font(.system(size: isSelected ? 13 : 12, weight: .semibold).monospacedDigit())
                                .foregroundStyle(isSelected ? Color.yellow : .white)
                                .rotationEffect(.degrees(model.iconRotation))
                                .frame(width: isSelected ? 40 : 32, height: isSelected ? 40 : 32)
                                .background(.black.opacity(0.35), in: .circle)
                                .contentShape(.circle)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Zoom \(lens.label)")
                        .accessibilityIdentifier("lens-\(lens.label)")
                    }
                }
            }
        }
        .frame(minHeight: 40)
        .contentShape(.rect)
        .simultaneousGesture(
            DragGesture(minimumDistance: 12)
                .onChanged { value in
                    if dragStart == nil { withAnimation { dragStart = model.zoom } }
                    // Each 90 points doubles or halves the zoom.
                    let factor: CGFloat = pow(CGFloat(2), -value.translation.width / 90)
                    model.setZoom((dragStart ?? 1) * factor)
                }
                .onEnded { _ in withAnimation(.easeOut.delay(0.5)) { dragStart = nil } }
        )
    }
}

private struct ZoomDial: View {
    let zoom: CGFloat
    let range: ClosedRange<CGFloat>

    var body: some View {
        Canvas { context, size in
            let perDoubling: CGFloat = 90
            var tick = (log2(range.lowerBound) * 10).rounded(.up)
            let last = log2(range.upperBound) * 10
            while tick <= last {
                let x = size.width / 2 + (tick / 10 - log2(zoom)) * perDoubling
                let major = Int(tick) % 10 == 0
                if x >= 0, x <= size.width {
                    let height: CGFloat = major ? 16 : 9
                    context.fill(Path(CGRect(x: x - 0.75, y: size.height - height, width: 1.5, height: height)),
                                 with: .color(.white.opacity(major ? 0.95 : 0.5)))
                }
                tick += 1
            }
            context.fill(Path(CGRect(x: size.width / 2 - 1, y: 0, width: 2, height: size.height)), with: .color(.yellow))
        }
        .frame(width: 280, height: 26)
        .mask(LinearGradient(colors: [.clear, .black, .black, .clear], startPoint: .leading, endPoint: .trailing))
        .accessibilityHidden(true)
    }
}

// MARK: - Overlays

private struct GridLines: View {
    var body: some View {
        GeometryReader { proxy in
            Path { path in
                for step in [1.0 / 3.0, 2.0 / 3.0] as [CGFloat] {
                    path.move(to: CGPoint(x: proxy.size.width * step, y: 0))
                    path.addLine(to: CGPoint(x: proxy.size.width * step, y: proxy.size.height))
                    path.move(to: CGPoint(x: 0, y: proxy.size.height * step))
                    path.addLine(to: CGPoint(x: proxy.size.width, y: proxy.size.height * step))
                }
            }
            .stroke(.white.opacity(0.4), lineWidth: 0.5)
        }
    }
}

private struct FocusSquare: View {
    let mark: CameraModel.FocusMark
    let exposure: Float
    @State private var settled = false

    var body: some View {
        ZStack {
            Rectangle().stroke(.yellow, lineWidth: 1).frame(width: 76, height: 76)
            Image(systemName: "sun.max.fill")
                .font(.system(size: 17))
                .foregroundStyle(.yellow)
                .offset(x: 54, y: CGFloat(-exposure) * 32)
        }
        .scaleEffect(settled ? 1 : 1.5)
        .position(mark.point)
        .allowsHitTesting(false)
        .onAppear { withAnimation(.easeOut(duration: 0.2)) { settled = true } }
        .accessibilityElement()
        .accessibilityIdentifier("focusSquare")
    }
}

private struct PermissionView: View {
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "camera.fill").font(.system(size: 44))
            Text("BetterCam needs the camera").font(.title3.weight(.semibold))
            Text("Turn on Camera and Microphone for BetterCam in Settings.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
            .buttonStyle(.glassProminent)
        }
        .padding(32)
    }
}
