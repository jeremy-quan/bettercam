import SwiftUI

/// The options that slide up over the controls.
struct SettingsPanel: View {
    @ObservedObject var model: CameraModel
    @State private var page: Page?

    private enum Page: String, Identifiable {
        case flash, timer, exposure, aspect, resolution
        var id: String { rawValue }
    }

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                if page != nil {
                    Button { withAnimation(.snappy) { page = nil } } label: {
                        Image(systemName: "chevron.left").frame(width: 32, height: 32).contentShape(.rect)
                    }
                    .accessibilityLabel("Back")
                    .accessibilityIdentifier("settingsBack")
                }
                Text(title).font(.headline)
                Spacer()
                Button { withAnimation(.snappy) { model.showsSettings = false } } label: {
                    Image(systemName: "xmark").frame(width: 32, height: 32).contentShape(.rect)
                }
                .accessibilityLabel("Close")
                .accessibilityIdentifier("settingsClose")
            }
            .buttonStyle(.plain)

            switch page {
            case nil: grid
            case .flash:
                choices(FlashSetting.allCases, title: \.title, selected: model.flash) { model.flash = $0 }
            case .timer:
                choices(TimerSetting.allCases, title: \.title, selected: model.timer) { model.timer = $0 }
            case .aspect:
                choices(PhotoAspect.allCases, title: \.title, selected: model.aspect) { choice in
                    withAnimation(.snappy) { model.aspect = choice }
                    model.applySettings()
                }
            case .resolution:
                choices(model.capabilities.videoQualities, title: \.title, selected: model.quality) {
                    model.quality = $0
                    model.applySettings()
                }
            case .exposure:
                VStack(spacing: 6) {
                    Text(String(format: "%+.1f", model.exposure)).font(.system(.body, weight: .semibold).monospacedDigit())
                    Slider(value: Binding(get: { model.exposure }, set: { model.setExposure($0) }),
                           in: model.capabilities.minExposureBias...max(model.capabilities.maxExposureBias,
                                                                         model.capabilities.minExposureBias + 0.1))
                        .tint(.yellow)
                }
            }
        }
        .padding(18)
        .glassEffect(.regular, in: .rect(cornerRadius: 32))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settingsPanel")
    }

    private var title: String {
        switch page {
        case nil: return model.mode.title
        case .flash: return "Flash"
        case .timer: return "Timer"
        case .exposure: return "Exposure"
        case .aspect: return "Aspect"
        case .resolution: return "Resolution"
        }
    }

    private var grid: some View {
        VStack(spacing: 14) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 3), spacing: 14) {
                if !model.mode.isMovie, model.capabilities.hasFlash {
                    tile("Flash", model.flash.title, model.flash.symbol, on: model.flash == .on) { open(.flash) }
                }
                if model.mode.isMovie, model.capabilities.hasTorch {
                    tile("Light", model.torch ? "On" : "Off", "bolt.fill", on: model.torch) { model.torch.toggle() }
                }
                if model.mode == .photo, model.capabilities.supportsLivePhoto {
                    tile("Live", model.liveIsOn ? "On" : "Off", "livephoto", on: model.liveIsOn) {
                        if model.aspect == .fourThree {
                            model.livePhoto.toggle()
                            model.applySettings()
                        } else {
                            model.show("Live Photo works with the 4:3 shape.")
                        }
                    }
                }
                tile("Timer", model.timer.title, "timer", on: model.timer != .off) { open(.timer) }
                tile("Exposure", String(format: "%+.1f", model.exposure), "plusminus.circle", on: model.exposure != 0) { open(.exposure) }
                if model.mode == .photo {
                    tile("Aspect", model.aspect.title, "aspectratio", on: model.aspect != .fourThree) { open(.aspect) }
                }
                if model.mode == .video {
                    tile("Resolution", model.quality.title, "4k.tv", on: false) { open(.resolution) }
                }
                tile("Grid", model.showsGrid ? "On" : "Off", "grid", on: model.showsGrid) { model.showsGrid.toggle() }
                tile("Mirror Front", model.mirrorFront ? "On" : "Off", "arrow.left.and.right.righttriangle.left.righttriangle.right",
                     on: model.mirrorFront) {
                    model.mirrorFront.toggle()
                    model.applySettings()
                }
            }
            ShareLink(item: Log.shared.url) {
                Label("Share diagnostic log", systemImage: "square.and.arrow.up").font(.footnote)
            }
            .foregroundStyle(.secondary)
        }
    }

    private func open(_ page: Page) { withAnimation(.snappy) { self.page = page } }

    private func tile(_ name: String, _ value: String, _ symbol: String, on: Bool,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(on ? Color.black : .white)
                    .frame(width: 58, height: 58)
                    .background(on ? Color.yellow : Color.white.opacity(0.14), in: .circle)
                Text(name).font(.caption.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
                Text(value).font(.caption2).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(name)
        .accessibilityValue(value)
        .accessibilityIdentifier("tile-\(name)")
    }

    private func choices<Choice: Identifiable & Equatable>(_ all: [Choice], title: KeyPath<Choice, String>, selected: Choice,
                                                           pick: @escaping (Choice) -> Void) -> some View {
        HStack(spacing: 8) {
            ForEach(all) { choice in
                Button { pick(choice) } label: {
                    Text(choice[keyPath: title])
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(choice == selected ? Color.black : .white)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(choice == selected ? Color.yellow : Color.white.opacity(0.14), in: .capsule)
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(choice == selected ? .isSelected : [])
                .accessibilityIdentifier("choice-\(choice[keyPath: title])")
            }
        }
    }
}
