//
//  RAVEStageRoomCollision.swift
//  RAVEStage
//
//  CPU-side raycasting over the room's reconstructed mesh, for a Metal stage
//  (no RealityKit collision to ask):
//  - Walkable-floor raycasting (floor + stairs) so a tap on the floor gives a
//    spot to walk to without hitting furniture or walls.
//  - Downward surface snapping so a dragged character's feet settle on the
//    floor, desk or table beneath it.
//  - A vertical-capsule intersection as a hit test for a body.
//  Foundation + simd and host-tested; building a chunk from an ARKit
//  `MeshAnchor` is in `RAVEStageRoomCollision+ARKit.swift`.
//
//  Moved from spatial-ai-character's MetalSpace (2026-11-21).
//

import Foundation
import simd

/// World-space geometry of one room mesh piece, ready for raycasting on any thread.
public struct RAVEStageRoomChunk: Sendable {
    public let id: UUID
    public let worldVertices: [SIMD3<Float>]
    public let allIndices: [UInt32]
    public let walkableIndices: [UInt32]
    public let boundsMin: SIMD3<Float>
    public let boundsMax: SIMD3<Float>
    public let walkableBoundsMin: SIMD3<Float>
    public let walkableBoundsMax: SIMD3<Float>
    /// Walls, ceiling, doors, windows: what stands between two rooms.
    public let architectureIndices: [UInt32]

    public var hasWalkable: Bool { !walkableIndices.isEmpty }

    /// `walkable(face)` says whether triangle `face` (indices `3*face ..< 3*face+3`)
    /// is floor or stairs. Triangles naming a vertex out of range are dropped
    /// from the walkable set.
    public init(id: UUID, worldVertices: [SIMD3<Float>], indices: [UInt32], walkable: (Int) -> Bool,
                architecture: (Int) -> Bool = { _ in false }) {
        self.id = id
        var bMin = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var bMax = -bMin
        for w in worldVertices {
            bMin = simd_min(bMin, w)
            bMax = simd_max(bMax, w)
        }
        var walkableIndices: [UInt32] = []
        var architectureIndices: [UInt32] = []
        var wMin = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var wMax = -wMin
        let count = worldVertices.count
        for face in 0..<(indices.count / 3) {
            let i0 = indices[face * 3], i1 = indices[face * 3 + 1], i2 = indices[face * 3 + 2]
            guard Int(i0) < count, Int(i1) < count, Int(i2) < count else { continue }
            if architecture(face) { architectureIndices.append(contentsOf: [i0, i1, i2]) }
            guard walkable(face) else { continue }
            walkableIndices.append(contentsOf: [i0, i1, i2])
            let v0 = worldVertices[Int(i0)], v1 = worldVertices[Int(i1)], v2 = worldVertices[Int(i2)]
            wMin = simd_min(wMin, simd_min(v0, simd_min(v1, v2)))
            wMax = simd_max(wMax, simd_max(v0, simd_max(v1, v2)))
        }
        self.worldVertices = worldVertices
        self.allIndices = indices
        self.walkableIndices = walkableIndices
        self.architectureIndices = architectureIndices
        self.boundsMin = bMin
        self.boundsMax = bMax
        self.walkableBoundsMin = wMin
        self.walkableBoundsMax = wMax
    }
}

public enum RAVEStageRaycast {

    /// Raycasts against walkable room surfaces (floor and stairs).
    /// Returns the closest hit point in `[minDistance, maxDistance]`.
    public static func raycastWalkable(
        origin: SIMD3<Float>,
        direction: SIMD3<Float>,
        chunks: [RAVEStageRoomChunk],
        minDistance: Float = 0.15,
        maxDistance: Float = 15.0
    ) -> SIMD3<Float>? {
        let len = simd_length(direction)
        guard len > 1e-5 else { return nil }
        let dir = direction / len
        let invDir = SIMD3<Float>(
            abs(dir.x) > 1e-6 ? 1 / dir.x : (dir.x >= 0 ? 1e6 : -1e6),
            abs(dir.y) > 1e-6 ? 1 / dir.y : (dir.y >= 0 ? 1e6 : -1e6),
            abs(dir.z) > 1e-6 ? 1 / dir.z : (dir.z >= 0 ? 1e6 : -1e6)
        )

        var bestT = maxDistance
        var found = false

        for chunk in chunks where chunk.hasWalkable {
            guard intersectsAABB(origin: origin, invDir: invDir,
                                 bMin: chunk.walkableBoundsMin, bMax: chunk.walkableBoundsMax,
                                 maxT: bestT) else { continue }
            let verts = chunk.worldVertices
            let indices = chunk.walkableIndices
            let count = indices.count
            var i = 0
            while i + 2 < count {
                let v0 = verts[Int(indices[i])]
                let v1 = verts[Int(indices[i + 1])]
                let v2 = verts[Int(indices[i + 2])]
                if let t = intersectTriangle(origin: origin, dir: dir, v0: v0, v1: v1, v2: v2),
                   t >= minDistance, t < bestT {
                    bestT = t
                    found = true
                }
                i += 3
            }
        }
        return found ? origin + dir * bestT : nil
    }

    /// Snaps `candidate` onto the highest room surface beneath `candidate.y + maxStepUp`.
    /// Matches RealityKit's `CharacterController.snappedToSurface` behavior for floor,
    /// desks, and tables, falling back to `fallbackY` when no mesh lies underneath.
    public static func snapToSurface(
        _ candidate: SIMD3<Float>,
        chunks: [RAVEStageRoomChunk],
        fallbackY: Float,
        maxStepUp: Float = 0.65,
        maxDrop: Float = 2.5
    ) -> SIMD3<Float> {
        guard !chunks.isEmpty else {
            return SIMD3<Float>(candidate.x, fallbackY, candidate.z)
        }
        let origin = SIMD3<Float>(candidate.x, candidate.y + maxStepUp, candidate.z)
        let dir = SIMD3<Float>(0, -1, 0)
        var bestT = maxStepUp + maxDrop
        var found = false

        for chunk in chunks {
            guard candidate.x >= chunk.boundsMin.x && candidate.x <= chunk.boundsMax.x &&
                  candidate.z >= chunk.boundsMin.z && candidate.z <= chunk.boundsMax.z &&
                  chunk.boundsMax.y >= origin.y - bestT && chunk.boundsMin.y <= origin.y else { continue }
            let verts = chunk.worldVertices
            let indices = chunk.allIndices
            let count = indices.count
            var i = 0
            while i + 2 < count {
                let v0 = verts[Int(indices[i])]
                let v1 = verts[Int(indices[i + 1])]
                let v2 = verts[Int(indices[i + 2])]
                // Fast XZ bounding rejection for vertical downward ray.
                let minX = min(v0.x, min(v1.x, v2.x))
                let maxX = max(v0.x, max(v1.x, v2.x))
                if candidate.x >= minX && candidate.x <= maxX {
                    let minZ = min(v0.z, min(v1.z, v2.z))
                    let maxZ = max(v0.z, max(v1.z, v2.z))
                    if candidate.z >= minZ && candidate.z <= maxZ {
                        if let t = intersectTriangle(origin: origin, dir: dir, v0: v0, v1: v1, v2: v2),
                           t >= 0, t < bestT {
                            bestT = t
                            found = true
                        }
                    }
                }
                i += 3
            }
        }
        if found {
            return SIMD3<Float>(candidate.x, origin.y - bestT, candidate.z)
        }
        return SIMD3<Float>(candidate.x, fallbackY, candidate.z)
    }

    /// Intersects a ray with the horizontal plane `y = planeY` (used as fallback
    /// floor when no scene-reconstruction mesh is present, e.g. Simulator).
    public static func intersectHorizontalPlane(
        origin: SIMD3<Float>,
        direction: SIMD3<Float>,
        y planeY: Float,
        minDistance: Float = 0.15,
        maxDistance: Float = 15.0
    ) -> SIMD3<Float>? {
        let len = simd_length(direction)
        guard len > 1e-5 else { return nil }
        let dir = direction / len
        guard abs(dir.y) > 1e-4 else { return nil }
        let t = (planeY - origin.y) / dir.y
        guard t >= minDistance, t <= maxDistance else { return nil }
        return origin + dir * t
    }

    /// Ray-vs-vertical-cylinder check around the character, used as a fallback
    /// hit test for pinches when tracking areas are unavailable.
    public static func rayHitsCharacter(
        origin: SIMD3<Float>,
        direction: SIMD3<Float>,
        feet: SIMD3<Float>,
        height: Float,
        radius: Float,
        maxDistance: Float = 10.0
    ) -> Float? {
        let len = simd_length(direction)
        guard len > 1e-5 else { return nil }
        let dir = direction / len
        let oc = SIMD2<Float>(origin.x - feet.x, origin.z - feet.z)
        let d = SIMD2<Float>(dir.x, dir.z)
        let a = simd_dot(d, d)
        if a < 1e-6 {
            guard simd_dot(oc, oc) <= radius * radius else { return nil }
            let t = (feet.y + height * 0.5 - origin.y) / (abs(dir.y) > 1e-5 ? dir.y : 1)
            return (t >= 0 && t <= maxDistance) ? t : nil
        }
        let b = 2 * simd_dot(oc, d)
        let c = simd_dot(oc, oc) - radius * radius
        let disc = b * b - 4 * a * c
        guard disc >= 0 else { return nil }
        let sqrtDisc = sqrt(disc)
        for t in [(-b - sqrtDisc) / (2 * a), (-b + sqrtDisc) / (2 * a)] where t >= 0.05 && t <= maxDistance {
            let y = origin.y + dir.y * t
            if y >= feet.y - 0.05 && y <= feet.y + height + 0.05 {
                return t
            }
        }
        return nil
    }

    /// Whether the room's architecture (walls, ceiling, doors, windows) crosses the segment from
    /// `from` to `to`, ignoring the last `margin` meters at each end (a probe by a wall, a
    /// character leaning on one).
    public static func architectureBlocks(from: SIMD3<Float>, to: SIMD3<Float>,
                                          chunks: [RAVEStageRoomChunk], margin: Float = 0.15) -> Bool {
        let delta = to - from
        let length = simd_length(delta)
        guard length > 2 * margin else { return false }
        let dir = delta / length
        let invDir = SIMD3<Float>(
            abs(dir.x) > 1e-6 ? 1 / dir.x : (dir.x >= 0 ? 1e6 : -1e6),
            abs(dir.y) > 1e-6 ? 1 / dir.y : (dir.y >= 0 ? 1e6 : -1e6),
            abs(dir.z) > 1e-6 ? 1 / dir.z : (dir.z >= 0 ? 1e6 : -1e6)
        )
        for chunk in chunks where !chunk.architectureIndices.isEmpty {
            guard intersectsAABB(origin: from, invDir: invDir, bMin: chunk.boundsMin, bMax: chunk.boundsMax,
                                 maxT: length) else { continue }
            let verts = chunk.worldVertices, indices = chunk.architectureIndices
            var i = 0
            while i + 2 < indices.count {
                if let t = intersectTriangle(origin: from, dir: dir, v0: verts[Int(indices[i])],
                                             v1: verts[Int(indices[i + 1])], v2: verts[Int(indices[i + 2])]),
                   t > margin, t < length - margin {
                    return true
                }
                i += 3
            }
        }
        return false
    }

    // MARK: - Primitives

    private static func intersectsAABB(
        origin: SIMD3<Float>,
        invDir: SIMD3<Float>,
        bMin: SIMD3<Float>,
        bMax: SIMD3<Float>,
        maxT: Float
    ) -> Bool {
        let t0 = (bMin - origin) * invDir
        let t1 = (bMax - origin) * invDir
        let tmin = simd_min(t0, t1)
        let tmax = simd_max(t0, t1)
        let near = max(tmin.x, max(tmin.y, tmin.z))
        let far = min(tmax.x, min(tmax.y, tmax.z))
        return far >= max(0, near) && near <= maxT
    }

    /// Möller–Trumbore ray-triangle intersection (two-sided).
    static func intersectTriangle(
        origin: SIMD3<Float>,
        dir: SIMD3<Float>,
        v0: SIMD3<Float>,
        v1: SIMD3<Float>,
        v2: SIMD3<Float>
    ) -> Float? {
        let e1 = v1 - v0
        let e2 = v2 - v0
        let pvec = simd_cross(dir, e2)
        let det = simd_dot(e1, pvec)
        guard abs(det) > 1e-6 else { return nil }
        let invDet = 1.0 / det
        let tvec = origin - v0
        let u = simd_dot(tvec, pvec) * invDet
        guard u >= 0, u <= 1 else { return nil }
        let qvec = simd_cross(tvec, e1)
        let v = simd_dot(dir, qvec) * invDet
        guard v >= 0, u + v <= 1 else { return nil }
        let t = simd_dot(e2, qvec) * invDet
        return t > 0 ? t : nil
    }
}

