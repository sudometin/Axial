import Foundation
import SceneKit
import AppKit
import Metal

/// A triangle mesh in world millimetres (RAS+), outward-facing counter-clockwise triangles.
struct Mesh {
    var vertices: [SIMD3<Float>] = []
    var normals: [SIMD3<Float>] = []
    var indices: [UInt32] = []

    var triangleCount: Int { indices.count / 3 }
    var isEmpty: Bool { indices.isEmpty }
}

/// Builds smooth surfaces from volumes with "surface nets" (one vertex per boundary cell,
/// one quad per boundary edge), then Taubin smoothing. Validated against a Python prototype:
/// meshes are closed and consistently oriented.
enum SurfaceBuilder {
    /// `field` is (nx · ny · nz), x fastest, and should be padded with an outside layer.
    /// Inside means value > iso. Vertices come out in grid coordinates.
    static func extract(field f: [Float], nx: Int, ny: Int, nz: Int, iso: Float) -> Mesh {
        guard nx > 1, ny > 1, nz > 1 else { return Mesh() }
        let sy = nx, sz = nx * ny
        let cx = nx - 1, cy = ny - 1, cz = nz - 1
        var cellVertex = [Int32](repeating: -1, count: cx * cy * cz)
        var vertices: [SIMD3<Float>] = []

        let corners: [(Int, Int, Int)] = [(0, 0, 0), (1, 0, 0), (0, 1, 0), (1, 1, 0), (0, 0, 1), (1, 0, 1), (0, 1, 1), (1, 1, 1)]
        let edges: [(Int, Int)] = [(0, 1), (2, 3), (4, 5), (6, 7), (0, 2), (1, 3), (4, 6), (5, 7), (0, 4), (1, 5), (2, 6), (3, 7)]
        var values = [Float](repeating: 0, count: 8)

        for z in 0..<cz {
            for y in 0..<cy {
                for x in 0..<cx {
                    var insideCount = 0
                    for c in 0..<8 {
                        let (i, j, k) = corners[c]
                        let v = f[(x + i) + (y + j) * sy + (z + k) * sz]
                        values[c] = v
                        if v > iso { insideCount += 1 }
                    }
                    guard insideCount > 0 && insideCount < 8 else { continue }
                    var sum = SIMD3<Float>(0, 0, 0)
                    var n: Float = 0
                    for (a, b) in edges {
                        let va = values[a], vb = values[b]
                        guard (va > iso) != (vb > iso) else { continue }
                        let t = (iso - va) / (vb - va)
                        let pa = SIMD3<Float>(Float(corners[a].0), Float(corners[a].1), Float(corners[a].2))
                        let pb = SIMD3<Float>(Float(corners[b].0), Float(corners[b].1), Float(corners[b].2))
                        sum += pa + (pb - pa) * t
                        n += 1
                    }
                    cellVertex[x + y * cx + z * cx * cy] = Int32(vertices.count)
                    vertices.append(SIMD3<Float>(Float(x), Float(y), Float(z)) + sum / n)
                }
            }
        }

        var indices: [UInt32] = []
        func cell(_ x: Int, _ y: Int, _ z: Int) -> UInt32 { UInt32(cellVertex[x + y * cx + z * cx * cy]) }
        func quad(_ q: [UInt32], _ insideFirst: Bool) {
            if insideFirst {
                indices += [q[0], q[1], q[2], q[0], q[2], q[3]]
            } else {
                indices += [q[0], q[2], q[1], q[0], q[3], q[2]]
            }
        }
        for z in 0..<cz {
            for y in 0..<cy {
                for x in 0..<cx {
                    let a = f[x + y * sy + z * sz] > iso
                    if y > 0 && z > 0 && a != (f[(x + 1) + y * sy + z * sz] > iso) {
                        quad([cell(x, y - 1, z - 1), cell(x, y, z - 1), cell(x, y, z), cell(x, y - 1, z)], a)
                    }
                    if x > 0 && z > 0 && a != (f[x + (y + 1) * sy + z * sz] > iso) {
                        quad([cell(x - 1, y, z - 1), cell(x - 1, y, z), cell(x, y, z), cell(x, y, z - 1)], a)
                    }
                    if x > 0 && y > 0 && a != (f[x + y * sy + (z + 1) * sz] > iso) {
                        quad([cell(x - 1, y - 1, z), cell(x, y - 1, z), cell(x, y, z), cell(x - 1, y, z)], a)
                    }
                }
            }
        }
        return Mesh(vertices: vertices, normals: [], indices: indices)
    }

    /// Taubin λ/μ smoothing: rounds off voxel steps without shrinking the surface.
    static func smooth(_ mesh: inout Mesh, iterations: Int = 4) {
        let n = mesh.vertices.count
        guard n > 0 else { return }
        var neighbours = [[Int32]](repeating: [], count: n)
        for t in stride(from: 0, to: mesh.indices.count, by: 3) {
            let a = Int(mesh.indices[t]), b = Int(mesh.indices[t + 1]), c = Int(mesh.indices[t + 2])
            neighbours[a] += [Int32(b), Int32(c)]
            neighbours[b] += [Int32(a), Int32(c)]
            neighbours[c] += [Int32(a), Int32(b)]
        }
        for step in 0..<(iterations * 2) {
            let factor: Float = step % 2 == 0 ? 0.5 : -0.53
            var next = mesh.vertices
            for i in 0..<n where !neighbours[i].isEmpty {
                var mean = SIMD3<Float>(0, 0, 0)
                for j in neighbours[i] { mean += mesh.vertices[Int(j)] }
                mean /= Float(neighbours[i].count)
                next[i] = mesh.vertices[i] + (mean - mesh.vertices[i]) * factor
            }
            mesh.vertices = next
        }
    }

    static func computeNormals(_ mesh: inout Mesh) {
        var normals = [SIMD3<Float>](repeating: .zero, count: mesh.vertices.count)
        for t in stride(from: 0, to: mesh.indices.count, by: 3) {
            let a = Int(mesh.indices[t]), b = Int(mesh.indices[t + 1]), c = Int(mesh.indices[t + 2])
            let face = simd_cross(mesh.vertices[b] - mesh.vertices[a], mesh.vertices[c] - mesh.vertices[a])
            normals[a] += face; normals[b] += face; normals[c] += face
        }
        mesh.normals = normals.map { simd_length($0) > 0 ? simd_normalize($0) : SIMD3<Float>(0, 0, 1) }
    }

    /// Maps grid coordinates to world mm and keeps triangles outward-facing.
    static func toWorld(_ mesh: inout Mesh, affine: Affine, scale: Float, offset: SIMD3<Float>) {
        let m = affine.m
        mesh.vertices = mesh.vertices.map { g in
            let v = g * scale + offset
            return SIMD3<Float>(
                Float(m[0][0]) * v.x + Float(m[0][1]) * v.y + Float(m[0][2]) * v.z + Float(m[0][3]),
                Float(m[1][0]) * v.x + Float(m[1][1]) * v.y + Float(m[1][2]) * v.z + Float(m[1][3]),
                Float(m[2][0]) * v.x + Float(m[2][1]) * v.y + Float(m[2][2]) * v.z + Float(m[2][3])
            )
        }
        let det = m[0][0] * (m[1][1] * m[2][2] - m[1][2] * m[2][1])
            - m[0][1] * (m[1][0] * m[2][2] - m[1][2] * m[2][0])
            + m[0][2] * (m[1][0] * m[2][1] - m[1][1] * m[2][0])
        if det < 0 {
            for t in stride(from: 0, to: mesh.indices.count, by: 3) { mesh.indices.swapAt(t + 1, t + 2) }
        }
    }

    /// Down-sampling factor that keeps the working grid at about 128 cells per side.
    static func factor(for volume: Volume) -> Int {
        max(1, Int((Double(max(volume.nx, volume.ny, volume.nz)) / 128).rounded(.up)))
    }

    /// One mesh per label present (label maps on the volume grid).
    static func labelMeshes(labels: [UInt8], volume: Volume, only wanted: Set<UInt8>? = nil) -> [UInt8: Mesh] {
        let s = factor(for: volume)
        let nx = volume.nx, ny = volume.ny, nz = volume.nz
        // Bounding boxes in block coordinates.
        var lo = [SIMD3<Int32>](repeating: SIMD3(Int32.max, Int32.max, Int32.max), count: 256)
        var hi = [SIMD3<Int32>](repeating: SIMD3(-1, -1, -1), count: 256)
        for z in 0..<nz {
            for y in 0..<ny {
                for x in 0..<nx {
                    let l = Int(labels[x + nx * (y + ny * z)])
                    guard l != 0 else { continue }
                    let b = SIMD3<Int32>(Int32(x / s), Int32(y / s), Int32(z / s))
                    lo[l] = pointwiseMin(lo[l], b)
                    hi[l] = pointwiseMax(hi[l], b)
                }
            }
        }
        let present = (1..<256).filter { hi[$0].x >= 0 && (wanted?.contains(UInt8($0)) ?? true) }
        var result: [UInt8: Mesh] = [:]
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: present.count) { idx in
            let label = present[idx]
            let b0 = lo[label], b1 = hi[label]
            // Padded block grid around the bounding box.
            let gx = Int(b1.x - b0.x) + 3, gy = Int(b1.y - b0.y) + 3, gz = Int(b1.z - b0.z) + 3
            var field = [Float](repeating: 0, count: gx * gy * gz)
            let weight = 1 / Float(s * s * s)
            let x0 = Int(b0.x) * s, x1 = min(nx, (Int(b1.x) + 1) * s)
            let y0 = Int(b0.y) * s, y1 = min(ny, (Int(b1.y) + 1) * s)
            let z0 = Int(b0.z) * s, z1 = min(nz, (Int(b1.z) + 1) * s)
            for z in z0..<z1 {
                for y in y0..<y1 {
                    let row = nx * (y + ny * z)
                    for x in x0..<x1 where labels[row + x] == UInt8(label) {
                        let i = x / s - Int(b0.x) + 1, j = y / s - Int(b0.y) + 1, k = z / s - Int(b0.z) + 1
                        field[i + gx * (j + gy * k)] += weight
                    }
                }
            }
            var mesh = extract(field: field, nx: gx, ny: gy, nz: gz, iso: 0.5)
            guard !mesh.isEmpty else { return }
            smooth(&mesh)
            // Grid point g ↔ block (g − 1 + b0) ↔ voxel centre (block · s + (s − 1)/2)
            let offset = SIMD3<Float>(Float(Int(b0.x) - 1), Float(Int(b0.y) - 1), Float(Int(b0.z) - 1)) * Float(s)
                + SIMD3<Float>(repeating: Float(s - 1) / 2)
            toWorld(&mesh, affine: volume.affine, scale: Float(s), offset: offset)
            computeNormals(&mesh)
            lock.lock(); result[UInt8(label)] = mesh; lock.unlock()
        }
        return result
    }

    /// Outer surface of the head from intensities (no segmentation needed).
    static func headMesh(voxels: [Float], volume: Volume, threshold: Float) -> Mesh {
        let s = factor(for: volume)
        let nx = volume.nx, ny = volume.ny, nz = volume.nz
        let bx = (nx + s - 1) / s, by = (ny + s - 1) / s, bz = (nz + s - 1) / s
        let gx = bx + 2, gy = by + 2, gz = bz + 2
        var field = [Float](repeating: 0, count: gx * gy * gz)
        var counts = [Float](repeating: 0, count: gx * gy * gz)
        for z in 0..<nz {
            for y in 0..<ny {
                let row = nx * (y + ny * z)
                for x in 0..<nx {
                    let g = (x / s + 1) + gx * ((y / s + 1) + gy * (z / s + 1))
                    field[g] += voxels[row + x]
                    counts[g] += 1
                }
            }
        }
        for i in field.indices where counts[i] > 0 { field[i] /= counts[i] }
        var mesh = extract(field: field, nx: gx, ny: gy, nz: gz, iso: threshold)
        guard !mesh.isEmpty else { return mesh }
        keepLargestPiece(&mesh)
        smooth(&mesh, iterations: 3)
        let offset = SIMD3<Float>(repeating: -Float(s)) + SIMD3<Float>(repeating: Float(s - 1) / 2)
        toWorld(&mesh, affine: volume.affine, scale: Float(s), offset: offset)
        computeNormals(&mesh)
        return mesh
    }

    /// Drops small disconnected pieces (noise above the threshold outside the head).
    static func keepLargestPiece(_ mesh: inout Mesh) {
        let n = mesh.vertices.count
        var parent = Array(0..<n)
        func find(_ i: Int) -> Int {
            var i = i
            while parent[i] != i { parent[i] = parent[parent[i]]; i = parent[i] }
            return i
        }
        for t in stride(from: 0, to: mesh.indices.count, by: 3) {
            let a = find(Int(mesh.indices[t])), b = find(Int(mesh.indices[t + 1])), c = find(Int(mesh.indices[t + 2]))
            parent[b] = a; parent[find(c)] = a
        }
        var size = [Int: Int]()
        for i in 0..<n { size[find(i), default: 0] += 1 }
        guard let biggest = size.max(by: { $0.value < $1.value })?.key else { return }
        var remap = [Int32](repeating: -1, count: n)
        var vertices: [SIMD3<Float>] = []
        for i in 0..<n where find(i) == biggest {
            remap[i] = Int32(vertices.count)
            vertices.append(mesh.vertices[i])
        }
        var indices: [UInt32] = []
        for t in stride(from: 0, to: mesh.indices.count, by: 3) where find(Int(mesh.indices[t])) == biggest {
            indices += [UInt32(remap[Int(mesh.indices[t])]), UInt32(remap[Int(mesh.indices[t + 1])]), UInt32(remap[Int(mesh.indices[t + 2])])]
        }
        mesh = Mesh(vertices: vertices, normals: [], indices: indices)
    }
}

// MARK: - STL

enum STLWriter {
    /// Binary STL in millimetres. Several meshes are written into one file.
    static func write(_ meshes: [Mesh], to url: URL) throws {
        let count = meshes.reduce(0) { $0 + $1.triangleCount }
        var data = Data(count: 80)
        data.setASCII("Axial STL export (mm)", at: 0, maxLength: 79)
        data.appendLE(UInt32(count))
        data.reserveCapacity(84 + count * 50)
        func put(_ v: SIMD3<Float>) {
            data.appendLE(v.x.bitPattern); data.appendLE(v.y.bitPattern); data.appendLE(v.z.bitPattern)
        }
        for mesh in meshes {
            for t in stride(from: 0, to: mesh.indices.count, by: 3) {
                let a = mesh.vertices[Int(mesh.indices[t])]
                let b = mesh.vertices[Int(mesh.indices[t + 1])]
                let c = mesh.vertices[Int(mesh.indices[t + 2])]
                let normal = simd_cross(b - a, c - a)
                put(simd_length(normal) > 0 ? simd_normalize(normal) : .zero)
                put(a); put(b); put(c)
                data.appendLE(UInt16(0))
            }
        }
        try data.write(to: url, options: .atomic)
    }
}

// MARK: - SceneKit scene

/// The 3-D view: one node per structure (or one for the head), centred and lit.
final class SurfaceScene {
    let scene = SCNScene()
    let camera = SCNNode()
    /// Turntable node (rotates about the vertical axis).
    let model = SCNNode()
    /// Holds the meshes; maps RAS (z up, y anterior) to SceneKit (y up, facing the camera).
    let anatomy = SCNNode()
    private(set) var nodes: [UInt8: SCNNode] = [:]
    let meshes: [UInt8: Mesh]
    let title: String

    /// `colors`: label → RGB. Label 0 is used for a single head surface.
    init(meshes: [UInt8: Mesh], colors: [UInt8: NSColor], title: String) {
        self.meshes = meshes
        self.title = title
        scene.background.contents = NSColor(red: 0.035, green: 0.04, blue: 0.05, alpha: 1)

        // Centre and size from the union of all meshes.
        var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude), hi = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for mesh in meshes.values {
            for v in mesh.vertices { lo = simd_min(lo, v); hi = simd_max(hi, v) }
        }
        let centre = meshes.isEmpty ? SIMD3<Float>(0, 0, 0) : (lo + hi) / 2
        let radius = meshes.isEmpty ? 100 : simd_length(hi - lo) / 2

        for (label, mesh) in meshes.sorted(by: { $0.key < $1.key }) {
            let node = SCNNode(geometry: SurfaceScene.geometry(mesh, color: colors[label] ?? .lightGray))
            node.name = "\(label)"
            anatomy.addChildNode(node)
            nodes[label] = node
        }
        // Centre the brain, turn superior up (−90° about x), then face anterior towards the camera (180° about y).
        anatomy.pivot = SCNMatrix4MakeTranslation(CGFloat(centre.x), CGFloat(centre.y), CGFloat(centre.z))
        anatomy.eulerAngles = SCNVector3(-CGFloat.pi / 2, 0, 0)
        model.addChildNode(anatomy)
        model.eulerAngles = SCNVector3(0, CGFloat.pi, 0)
        scene.rootNode.addChildNode(model)

        camera.camera = SCNCamera()
        camera.camera?.zFar = Double(radius) * 20
        camera.camera?.fieldOfView = 35
        camera.position = SCNVector3(0, CGFloat(radius) * 0.15, CGFloat(radius) * 3.2)
        scene.rootNode.addChildNode(camera)

        let key = SCNNode()
        key.light = SCNLight()
        key.light?.type = .directional
        key.light?.intensity = 900
        key.eulerAngles = SCNVector3(-0.6, 0.5, 0)
        camera.addChildNode(key)
        let fill = SCNNode()
        fill.light = SCNLight()
        fill.light?.type = .ambient
        fill.light?.intensity = 350
        scene.rootNode.addChildNode(fill)
    }

    static func geometry(_ mesh: Mesh, color: NSColor) -> SCNGeometry {
        let vertices = SCNGeometrySource(vertices: mesh.vertices.map { SCNVector3(CGFloat($0.x), CGFloat($0.y), CGFloat($0.z)) })
        let normals = SCNGeometrySource(normals: mesh.normals.map { SCNVector3(CGFloat($0.x), CGFloat($0.y), CGFloat($0.z)) })
        let element = SCNGeometryElement(indices: mesh.indices, primitiveType: .triangles)
        let geometry = SCNGeometry(sources: [vertices, normals], elements: [element])
        let material = SCNMaterial()
        material.lightingModel = .physicallyBased
        material.diffuse.contents = color
        material.roughness.contents = 0.55
        material.metalness.contents = 0.0
        geometry.materials = [material]
        return geometry
    }

    /// Hidden labels disappear; with a highlight, everything else turns translucent.
    func update(hidden: Set<UInt8>, highlighted: UInt8?) {
        for (label, node) in nodes {
            node.isHidden = hidden.contains(label)
            let dim = highlighted != nil && highlighted != label
            node.opacity = dim ? 0.12 : 1
            node.geometry?.firstMaterial?.emission.contents = highlighted == label
                ? NSColor(white: 0.25, alpha: 1) : NSColor.black
        }
    }

    func visibleMeshes(hidden: Set<UInt8>) -> [Mesh] {
        meshes.filter { !hidden.contains($0.key) }.map(\.value)
    }

    /// Renders a turntable frame offscreen (for video export).
    func snapshot(angle: CGFloat, size: CGSize, device: MTLDevice?) -> CGImage? {
        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = scene
        renderer.pointOfView = camera
        let saved = model.eulerAngles
        model.eulerAngles = SCNVector3(0, CGFloat.pi + angle, 0)
        defer { model.eulerAngles = saved }
        let image = renderer.snapshot(atTime: 0, with: size, antialiasingMode: .multisampling4X)
        var rect = CGRect(origin: .zero, size: size)
        return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }
}
