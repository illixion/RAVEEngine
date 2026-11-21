//
//  RAVEStageRoomCollision+ARKit.swift
//  RAVEStage
//
//  Room chunks and surface classes from ARKit's scene reconstruction.
//

#if os(visionOS)

import ARKit
import Foundation
import simd

/// Which reconstructed surfaces a stage treats as what. The same split the
/// RealityKit character uses: floor and stairs are walkable; walls, ceiling,
/// doors, windows and TVs are the room's architecture (cyan in the wireframe),
/// everything else an obstruction (orange).
public enum RAVEStageRoomClasses {
    public static func isWalkable(_ raw: UInt8) -> Bool {
        switch SurfaceClassification(rawValue: SurfaceClassification.RawValue(raw)) {
        case .floor, .stairs: true
        default: false
        }
    }

    public static func isArchitecture(_ raw: UInt8) -> Bool {
        switch SurfaceClassification(rawValue: SurfaceClassification.RawValue(raw)) {
        case .wall, .ceiling, .door, .window, .tv: true
        default: false
        }
    }

    /// Each face's class byte, or an empty array when the anchor has none.
    static func faceClasses(_ geometry: MeshAnchor.Geometry) -> [UInt8] {
        guard let source = geometry.classifications else { return [] }
        let base = source.buffer.contents().advanced(by: source.offset)
        return (0..<source.count).map {
            base.advanced(by: $0 * source.stride).assumingMemoryBound(to: UInt8.self).pointee
        }
    }
}

extension RAVEStageRoomChunk {
    public init(anchor: MeshAnchor) {
        let geometry = anchor.geometry
        let transform = anchor.originFromAnchorTransform
        let source = geometry.vertices
        let base = source.buffer.contents().advanced(by: source.offset)
        let vertices = (0..<source.count).map { i -> SIMD3<Float> in
            let local = base.advanced(by: i * source.stride).assumingMemoryBound(to: SIMD3<Float>.self).pointee
            let w = transform * SIMD4<Float>(local.x, local.y, local.z, 1)
            return SIMD3(w.x, w.y, w.z)
        }
        let classes = RAVEStageRoomClasses.faceClasses(geometry)
        self.init(id: anchor.id, worldVertices: vertices, indices: geometry.faces.raveStageIndices(),
                  walkable: { face in face < classes.count && RAVEStageRoomClasses.isWalkable(classes[face]) },
                  architecture: { face in face < classes.count && RAVEStageRoomClasses.isArchitecture(classes[face]) })
    }
}

extension GeometryElement {
    /// The faces as 32-bit indices, whatever their stored width.
    func raveStageIndices() -> [UInt32] {
        let base = buffer.contents()
        let total = count * (primitive == .triangle ? 3 : 2)
        if bytesPerIndex == 2 {
            let p = base.assumingMemoryBound(to: UInt16.self)
            return (0..<total).map { UInt32(p[$0]) }
        }
        let p = base.assumingMemoryBound(to: UInt32.self)
        return Array(UnsafeBufferPointer(start: p, count: total))
    }
}

#endif
