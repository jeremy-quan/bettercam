import AVFoundation
import AVKit
import SwiftUI
import UIKit

/// Shows the live picture and turns touches and hardware buttons into camera actions.
final class PreviewView: UIView {
    private(set) var layers: [CameraPosition: CALayer] = [:]
    private var active: CameraPosition = .back
    private let blur = UIVisualEffectView(effect: nil)
    private var hideBlurWork: DispatchWorkItem?

    var onTap: ((_ view: CGPoint, _ device: CGPoint) -> Void)?
    var onLongPress: ((_ view: CGPoint, _ device: CGPoint) -> Void)?
    var onPinch: ((_ scale: CGFloat, _ began: Bool) -> Void)?
    var onVerticalDrag: ((_ change: CGFloat) -> Void)?
    var onSwipe: ((UISwipeGestureRecognizer.Direction) -> Void)?
    var onHardwareButton: ((_ pressed: Bool) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        blur.isUserInteractionEnabled = false
        addSubview(blur)

        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
        let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
        press.minimumPressDuration = 0.6
        addGestureRecognizer(press)
        addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:))))
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        pan.maximumNumberOfTouches = 1
        addGestureRecognizer(pan)

        // Volume buttons and Camera Control.
        addInteraction(AVCaptureEventInteraction { [weak self] event in
            switch event.phase {
            case .began: self?.onHardwareButton?(true)
            case .ended, .cancelled: self?.onHardwareButton?(false)
            @unknown default: break
            }
        })
        isAccessibilityElement = true
        accessibilityIdentifier = "viewfinder"
        accessibilityLabel = "Viewfinder"
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func install(_ newLayers: [CameraPosition: CALayer], active: CameraPosition) {
        layers.values.forEach { $0.removeFromSuperlayer() }
        layers = newLayers
        for layer in newLayers.values where layer.superlayer !== self.layer {
            (layer as? AVCaptureVideoPreviewLayer)?.videoGravity = .resizeAspectFill
            layer.frame = bounds
            self.layer.insertSublayer(layer, at: 0)
        }
        self.active = active
        updateVisibility()
    }

    func setActive(_ position: CameraPosition) {
        active = position
        updateVisibility()
        accessibilityValue = position.rawValue
    }

    private func updateVisibility() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let visible = layers[active]
        visible?.isHidden = false
        for layer in layers.values where layer !== visible { layer.isHidden = true }
        CATransaction.commit()
    }

    /// Hides the picture while a camera starts. It clears itself if nothing else does.
    func coverForChange() {
        hideBlurWork?.cancel()
        UIView.animate(withDuration: 0.15) { self.blur.effect = UIBlurEffect(style: .systemUltraThinMaterialDark) }
        let work = DispatchWorkItem { [weak self] in self?.uncover() }
        hideBlurWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
    }

    func uncover() {
        hideBlurWork?.cancel()
        UIView.animate(withDuration: 0.3, delay: 0.1) { self.blur.effect = nil }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layers.values.forEach { $0.frame = bounds }
        CATransaction.commit()
        blur.frame = bounds
    }

    // MARK: Touches

    private func devicePoint(_ point: CGPoint) -> CGPoint {
        if let preview = layers[active] as? AVCaptureVideoPreviewLayer {
            return preview.captureDevicePointConverted(fromLayerPoint: point)
        }
        return CGPoint(x: point.y / max(bounds.height, 1), y: 1 - point.x / max(bounds.width, 1))
    }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        let point = gesture.location(in: self)
        onTap?(point, devicePoint(point))
    }

    @objc private func pressed(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        let point = gesture.location(in: self)
        onLongPress?(point, devicePoint(point))
    }

    @objc private func pinched(_ gesture: UIPinchGestureRecognizer) {
        switch gesture.state {
        case .began: onPinch?(1, true)
        case .changed: onPinch?(gesture.scale, false)
        default: break
        }
    }

    @objc private func panned(_ gesture: UIPanGestureRecognizer) {
        let moved = gesture.translation(in: self)
        switch gesture.state {
        case .changed:
            if abs(moved.y) > abs(moved.x) { onVerticalDrag?(gesture.velocity(in: self).y) }
        case .ended:
            if abs(moved.x) > 50, abs(moved.x) > abs(moved.y) * 1.5 {
                onSwipe?(moved.x < 0 ? .left : .right)
            } else if abs(moved.y) > 60, abs(moved.y) > abs(moved.x) * 1.5 {
                onSwipe?(moved.y < 0 ? .up : .down)
            }
        default: break
        }
    }
}

struct PreviewContainer: UIViewRepresentable {
    let view: PreviewView
    func makeUIView(context: Context) -> PreviewView { view }
    func updateUIView(_ uiView: PreviewView, context: Context) {}
}
