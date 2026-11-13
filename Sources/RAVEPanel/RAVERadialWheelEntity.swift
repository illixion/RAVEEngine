#if os(visionOS)
import RealityKit
import SwiftUI

// A radial menu (RAVESleeveRadial) drawn on its own in a RealityKit scene,
// with no sleeve under it: the wheel a hand opens where it is and travels
// across (RAVEInput's `RAVERadialHandMenu` detects the pinch; `.travel`
// geometry is sized for it). It is the sleeve's wheel, so a menu looks the
// same wherever it opens.
//
// The owner keeps the `RAVESleeveRadial`, points it and releases it; this only
// shows its view. The wheel's wedges are not wired to pinches here: a wheel
// opened by a hand is picked by that hand's travel.

/// One radial wheel as an entity. Add `root` under a scene's root and call
/// `show` each frame.
@MainActor
public final class RAVERadialWheelEntity {
    public let root = Entity()
    private let content = Entity()
    private let model = RAVESleeveRadialModel()

    /// - Parameter wheel: draws the menu; nil for `RAVESleeveRadialWheel`.
    public init(wheel: ((RAVESleeveRadialModel) -> AnyView)? = nil) {
        root.name = "RAVERadialWheel"
        let view = wheel?(model) ?? AnyView(RAVESleeveRadialWheel(model: model).allowsHitTesting(false))
        content.components.set(ViewAttachmentComponent(rootView: view))
        root.addChild(content)
        root.isEnabled = false
    }

    public var isShown: Bool { root.isEnabled }

    /// Shows `view` at its transform (world space), or hides the wheel for nil.
    public func show(_ view: RAVESleeveRadialView?) {
        guard let view else {
            if root.isEnabled { root.isEnabled = false }
            return
        }
        if model.wedges != view.wedges { model.wedges = view.wedges }
        if model.geometry != view.geometry { model.geometry = view.geometry }
        if model.armedLabel != view.armedLabel { model.armedLabel = view.armedLabel }
        root.setTransformMatrix(view.transform, relativeTo: nil)
        let natural = content.components[ViewAttachmentComponent.self]?.bounds.extents.x ?? 0
        let scale = natural > 0 ? view.geometry.memberOuter * 2 / natural : 1
        if abs(content.scale.x - scale) > 1e-4 { content.scale = SIMD3(repeating: scale) }
        root.isEnabled = true
    }
}
#endif
