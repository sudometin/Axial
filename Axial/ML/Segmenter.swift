import Foundation

enum SegmentationError: LocalizedError {
    case notThreeDimensional

    var errorDescription: String? {
        switch self {
        case .notThreeDimensional: "Segmentation needs a 3-D volume."
        }
    }
}

/// Runs a MeshNet model on a volume, entirely on this Mac:
/// 1. conform to a 256³, 1 mm, LIA grid (the space the models were trained in),
/// 2. normalise intensities, 3. MeshNet on the GPU (MPSGraph), 4. keep the largest connected
/// component, 5. resample the labels back onto the volume's own grid.
enum Segmenter {
    static let dim = 256

    static func run(_ volume: Volume, model: SegmentationModel,
                    progress: @escaping (String) -> Void) async throws -> LabelMap {
        try runSync(volume, model: model, progress: progress)
    }

    /// Blocking version; call it off the main thread.
    static func runSync(_ volume: Volume, model: SegmentationModel,
                        progress: @escaping (String) -> Void) throws -> LabelMap {
        guard !volume.isTwoDimensional else { throw SegmentationError.notThreeDimensional }
        let start = Date()

        progress("Preparing…")
        let conformed = conform(volume)
        let input = normalize(conformed, model.normalization)

        progress("Loading model…")
        let engine = try engine(for: model)

        var raw = try engine.run(input) { layer, total in
            progress("Running on GPU · layer \(layer) of \(total)")
        }

        progress("Cleaning up…")
        keepLargestComponent(&raw)
        let labels = resampleToVolume(raw, volume: volume)
        return LabelMap.make(model: model, labels: labels, volume: volume,
                             duration: Date().timeIntervalSince(start), device: engine.deviceName)
    }

    private static var engines: [SegmentationModel: MeshNetGPU] = [:]
    private static let engineLock = NSLock()

    private static func engine(for model: SegmentationModel) throws -> MeshNetGPU {
        engineLock.lock(); defer { engineLock.unlock() }
        if let cached = engines[model] { return cached }
        let engine = try MeshNetGPU(model: model, dim: dim)
        engines[model] = engine
        return engine
    }

    // MARK: Conform (mirrors BrainChop / niimath conform)

    /// Centre-aligned map between conformed voxels and world (RAS mm):
    /// world = centre + M · (p − 128), with M the LIA direction matrix.
    private struct ConformGeometry {
        let centre: [Double]
        init(_ volume: Volume) {
            centre = volume.affine.apply([Double(volume.nx) / 2, Double(volume.ny) / 2, Double(volume.nz) / 2])
        }
        func world(i: Double, j: Double, k: Double) -> [Double] {
            [centre[0] - (i - 128), centre[1] + (k - 128), centre[2] - (j - 128)]
        }
        func conformed(world w: [Double]) -> (Double, Double, Double) {
            (128 - (w[0] - centre[0]), 128 - (w[2] - centre[2]), 128 + (w[1] - centre[1]))
        }
    }

    /// Returns 256³ uint8 intensities, index = i + 256·j + 65536·k.
    static func conform(_ volume: Volume) -> [UInt8] {
        let scaled = scaleIntensity(volume.voxels)
        let geo = ConformGeometry(volume)
        let inv = invert(volume.affine)
        let nx = volume.nx, ny = volume.ny, nz = volume.nz, nxy = nx * ny
        var out = [UInt8](repeating: 0, count: dim * dim * dim)

        // world → source voxel is affine, so step it incrementally along i.
        func source(_ w: [Double]) -> [Double] {
            let d = [w[0] - inv.t[0], w[1] - inv.t[1], w[2] - inv.t[2]]
            return (0..<3).map { r in inv.m[r][0] * d[0] + inv.m[r][1] * d[1] + inv.m[r][2] * d[2] }
        }
        let origin = source(geo.world(i: 0, j: 0, k: 0))
        let stepI = zip(source(geo.world(i: 1, j: 0, k: 0)), origin).map { $0 - $1 }
        let stepJ = zip(source(geo.world(i: 0, j: 1, k: 0)), origin).map { $0 - $1 }
        let stepK = zip(source(geo.world(i: 0, j: 0, k: 1)), origin).map { $0 - $1 }

        scaled.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { buffer in
                let dst = buffer // non-inout copy for the concurrent closure
                DispatchQueue.concurrentPerform(iterations: dim) { k in
                    for j in 0..<dim {
                        var fx = origin[0] + Double(j) * stepJ[0] + Double(k) * stepK[0]
                        var fy = origin[1] + Double(j) * stepJ[1] + Double(k) * stepK[1]
                        var fz = origin[2] + Double(j) * stepJ[2] + Double(k) * stepK[2]
                        let row = j * dim + k * dim * dim
                        for i in 0..<dim {
                            let ix = Int(fx.rounded(.down)), iy = Int(fy.rounded(.down)), iz = Int(fz.rounded(.down))
                            if ix >= 0, iy >= 0, iz >= 0, ix + 1 < nx, iy + 1 < ny, iz + 1 < nz {
                                let dx = Float(fx - Double(ix)), dy = Float(fy - Double(iy)), dz = Float(fz - Double(iz))
                                let p = ix + iy * nx + iz * nxy
                                let c00 = src[p] * (1 - dx) + src[p + 1] * dx
                                let c10 = src[p + nx] * (1 - dx) + src[p + nx + 1] * dx
                                let c01 = src[p + nxy] * (1 - dx) + src[p + nxy + 1] * dx
                                let c11 = src[p + nxy + nx] * (1 - dx) + src[p + nxy + nx + 1] * dx
                                let v = (c00 * (1 - dy) + c10 * dy) * (1 - dz) + (c01 * (1 - dy) + c11 * dy) * dz
                                dst[row + i] = UInt8(min(max(v.rounded(), 0), 255))
                            }
                            fx += stepI[0]; fy += stepI[1]; fz += stepI[2]
                        }
                    }
                }
            }
        }
        return out
    }

    /// niimath's training-intensity transform: map [min, ~98th percentile of non-zero] to 0…255.
    static func scaleIntensity(_ values: [Float]) -> [Float] {
        let n = values.count
        guard n > 0 else { return values }
        var lo = Float.infinity, hi = -Float.infinity
        var nonZero = 0, negative = 0
        for v in values where v.isFinite {
            lo = min(lo, v); hi = max(hi, v)
            if abs(v) >= 1e-15 { nonZero += 1 }
            if v < 0 { negative += 1 }
        }
        if lo < 0 && 100 * Double(negative) / Double(n) < 2 { lo = 0 }
        let bin = (hi - lo) / 1000
        guard bin.isFinite, bin > 0 else { return values.map { min(max($0.isFinite ? $0 : 0, 0), 255) } }
        var hist = [Int](repeating: 0, count: 1000)
        for v in values {
            let raw = ((v.isFinite ? v : 0) - lo) / bin
            hist[!(raw > 0) ? 0 : !(raw < 999) ? 999 : Int(raw)] += 1
        }
        let nth = n - Int(0.02 * Double(nonZero))
        var cumulative = 0, idx = 0
        while idx < 999 {
            cumulative += hist[idx]
            if cumulative + hist[idx + 1] >= nth { break }
            idx += 1
        }
        let top = Float(idx) * bin + lo
        let scale: Float = top != lo ? 255 / (top - lo) : 1
        return values.map { v in min(max(scale * ((v.isFinite ? v : 0) - lo), 0), 255) }
    }

    private static func invert(_ a: Affine) -> (m: [[Double]], t: [Double]) {
        let m = a.m
        let det = m[0][0] * (m[1][1] * m[2][2] - m[1][2] * m[2][1])
            - m[0][1] * (m[1][0] * m[2][2] - m[1][2] * m[2][0])
            + m[0][2] * (m[1][0] * m[2][1] - m[1][1] * m[2][0])
        let d = abs(det) > 1e-12 ? det : 1
        let inv: [[Double]] = [
            [(m[1][1] * m[2][2] - m[1][2] * m[2][1]) / d, (m[0][2] * m[2][1] - m[0][1] * m[2][2]) / d, (m[0][1] * m[1][2] - m[0][2] * m[1][1]) / d],
            [(m[1][2] * m[2][0] - m[1][0] * m[2][2]) / d, (m[0][0] * m[2][2] - m[0][2] * m[2][0]) / d, (m[0][2] * m[1][0] - m[0][0] * m[1][2]) / d],
            [(m[1][0] * m[2][1] - m[1][1] * m[2][0]) / d, (m[0][1] * m[2][0] - m[0][0] * m[2][1]) / d, (m[0][0] * m[1][1] - m[0][1] * m[1][0]) / d],
        ]
        return (inv, [m[0][3], m[1][3], m[2][3]])
    }

    // MARK: Normalisation (mirrors BrainChop's per-model quantile scaling)

    static func normalize(_ u8: [UInt8], _ norm: SegmentationModel.Normalization) -> [Float] {
        var cumulative = [Int](repeating: 0, count: 256)
        for v in u8 { cumulative[Int(v)] += 1 }
        for i in 1..<256 { cumulative[i] += cumulative[i - 1] }
        let count = u8.count

        func valueAtRank(_ rank: Int) -> Int {
            var bin = 0
            while bin < 255 && cumulative[bin] <= rank { bin += 1 }
            return bin
        }
        let low: Float, high: Float
        switch norm.mode {
        case .linear:
            func quantile(_ q: Double) -> Float {
                let rank = q * Double(count - 1)
                let base = rank.rounded(.down)
                let t = rank - base
                let a = Double(valueAtRank(Int(base))), b = Double(valueAtRank(Int(base) + 1))
                return Float(t < 0.5 ? a + (b - a) * t : b - (b - a) * (1 - t))
            }
            low = quantile(norm.low)
            high = quantile(norm.high)
        case .rank:
            low = Float(valueAtRank(Int(Double(count) * norm.low)))
            high = Float(valueAtRank(Int((Double(count) * norm.high).rounded(.up)) - 1))
        }
        var denominator = high - low + norm.epsilon
        if !(denominator > 0) { denominator = 1 }
        let clamp = norm.clamp
        return u8.map { v in
            let x = (Float(v) - low) / denominator
            return clamp ? min(max(x, 0), 1) : x
        }
    }

    // MARK: Post-processing

    /// Keeps only the largest 6-connected component of non-zero voxels (drops islands outside the head).
    static func keepLargestComponent(_ labels: inout [UInt8]) {
        let n = labels.count
        var component = [Int32](repeating: 0, count: n)
        var queue = [Int32](repeating: 0, count: n)
        var best: Int32 = 0, bestSize = 0
        var next: Int32 = 0
        let d = dim, dd = dim * dim
        for seed in 0..<n where labels[seed] != 0 && component[seed] == 0 {
            next += 1
            var head = 0, tail = 0
            queue[tail] = Int32(seed); tail += 1
            component[seed] = next
            while head < tail {
                let p = Int(queue[head]); head += 1
                let i = p % d, j = (p / d) % d, k = p / dd
                @inline(__always) func visit(_ q: Int) {
                    if labels[q] != 0 && component[q] == 0 {
                        component[q] = next
                        queue[tail] = Int32(q); tail += 1
                    }
                }
                if i > 0 { visit(p - 1) }
                if i < d - 1 { visit(p + 1) }
                if j > 0 { visit(p - d) }
                if j < d - 1 { visit(p + d) }
                if k > 0 { visit(p - dd) }
                if k < d - 1 { visit(p + dd) }
            }
            if tail > bestSize { bestSize = tail; best = next }
        }
        guard best != 0 else { return }
        for p in 0..<n where component[p] != best { labels[p] = 0 }
    }

    /// Nearest-neighbour resampling of conformed labels onto the volume's voxel grid.
    static func resampleToVolume(_ conformed: [UInt8], volume: Volume) -> [UInt8] {
        let geo = ConformGeometry(volume)
        let nx = volume.nx, ny = volume.ny, nz = volume.nz
        var out = [UInt8](repeating: 0, count: nx * ny * nz)
        out.withUnsafeMutableBufferPointer { buffer in
            let dst = buffer
            conformed.withUnsafeBufferPointer { src in
                DispatchQueue.concurrentPerform(iterations: nz) { z in
                    for y in 0..<ny {
                        for x in 0..<nx {
                            let w = volume.affine.apply([Double(x), Double(y), Double(z)])
                            let (ci, cj, ck) = geo.conformed(world: w)
                            let i = Int(ci.rounded()), j = Int(cj.rounded()), k = Int(ck.rounded())
                            guard i >= 0, j >= 0, k >= 0, i < dim, j < dim, k < dim else { continue }
                            dst[x + nx * (y + ny * z)] = src[i + j * dim + k * dim * dim]
                        }
                    }
                }
            }
        }
        return out
    }
}
