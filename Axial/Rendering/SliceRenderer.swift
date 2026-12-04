import Foundation
import CoreGraphics

enum Plane: String, CaseIterable, Identifiable {
    case axial = "Axial"
    case coronal = "Coronal"
    case sagittal = "Sagittal"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .axial: "square.split.2x2"
        case .coronal: "rectangle.split.2x1"
        case .sagittal: "rectangle.split.1x2"
        }
    }
}

struct OrientationLabels: Equatable {
    var left = ""
    var right = ""
    var top = ""
    var bottom = ""
    static let none = OrientationLabels()
}

/// Maps between a 2-D display plane and voxel space of a canonical (RAS+) volume.
///
/// * Axial: patient anterior at the top. Coronal and sagittal: superior at the top.
/// * Neurological convention by default (patient left on screen left); radiological flips it.
/// * Sagittal: anterior on screen left.
struct PlaneGeometry {
    let plane: Plane
    let nx: Int, ny: Int, nz: Int
    let spacing: [Double]
    let radiological: Bool

    init(volume: Volume, plane: Plane, radiological: Bool) {
        self.plane = plane
        nx = volume.nx; ny = volume.ny; nz = volume.nz
        spacing = volume.spacing
        self.radiological = radiological
    }

    var width: Int { plane == .sagittal ? ny : nx }
    var height: Int { plane == .axial ? ny : nz }
    var horizontalAxis: Int { plane == .sagittal ? 1 : 0 }
    var verticalAxis: Int { plane == .axial ? 1 : 2 }

    var physicalSize: CGSize {
        CGSize(width: Double(width) * spacing[horizontalAxis], height: Double(height) * spacing[verticalAxis])
    }

    var sliceCount: Int {
        switch plane {
        case .axial: nz
        case .coronal: ny
        case .sagittal: nx
        }
    }

    func sliceIndex(of v: Voxel) -> Int {
        switch plane {
        case .axial: v.z
        case .coronal: v.y
        case .sagittal: v.x
        }
    }

    func moving(_ v: Voxel, toSlice s: Int) -> Voxel {
        var out = v
        switch plane {
        case .axial: out.z = s
        case .coronal: out.y = s
        case .sagittal: out.x = s
        }
        return out
    }

    private func flipX(_ value: Int) -> Int { radiological ? nx - 1 - value : value }

    /// The voxel under display pixel (col, row); the through-plane coordinate comes from `base`.
    func voxel(col: Int, row: Int, base: Voxel) -> Voxel {
        var v = base
        switch plane {
        case .axial: v.x = flipX(col); v.y = ny - 1 - row
        case .coronal: v.x = flipX(col); v.z = nz - 1 - row
        case .sagittal: v.y = ny - 1 - col; v.z = nz - 1 - row
        }
        return v
    }

    func pixel(for v: Voxel) -> (col: Int, row: Int) {
        switch plane {
        case .axial: return (col: flipX(v.x), row: ny - 1 - v.y)
        case .coronal: return (col: flipX(v.x), row: nz - 1 - v.z)
        case .sagittal: return (col: ny - 1 - v.y, row: nz - 1 - v.z)
        }
    }

    /// Linear-index walk for a slice: index(col, row) = start + col·dc + row·dr.
    func walk(slice s: Int) -> (start: Int, dc: Int, dr: Int) {
        let sliceSize = nx * ny
        let xStart = radiological ? nx - 1 : 0
        let dx = radiological ? -1 : 1
        switch plane {
        case .axial:
            return (xStart + (ny - 1) * nx + s * sliceSize, dx, -nx)
        case .coronal:
            return (xStart + s * nx + (nz - 1) * sliceSize, dx, -sliceSize)
        case .sagittal:
            return (s + (ny - 1) * nx + (nz - 1) * sliceSize, -nx, -sliceSize)
        }
    }

    var labels: OrientationLabels {
        let left = radiological ? "R" : "L"
        let right = radiological ? "L" : "R"
        switch plane {
        case .axial: return OrientationLabels(left: left, right: right, top: "A", bottom: "P")
        case .coronal: return OrientationLabels(left: left, right: right, top: "S", bottom: "I")
        case .sagittal: return OrientationLabels(left: "A", right: "P", top: "S", bottom: "I")
        }
    }
}

enum SliceRenderer {
    /// Extracts one slice in display orientation.
    static func slice(_ volume: Volume, geometry g: PlaneGeometry, index: Int) -> [Float] {
        slice(volume.voxels, geometry: g, index: index)
    }

    /// Extracts one slice of any array on the volume's grid (e.g. a 4-D frame or a resampled overlay).
    static func slice(_ voxels: [Float], geometry g: PlaneGeometry, index: Int) -> [Float] {
        let w = g.width, h = g.height
        var out = [Float](repeating: 0, count: w * h)
        let s = min(max(index, 0), g.sliceCount - 1)
        let (start, dc, dr) = g.walk(slice: s)
        voxels.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                for row in 0..<h {
                    var i = start + row * dr
                    let o = row * w
                    for col in 0..<w {
                        dst[o + col] = src[i]
                        i += dc
                    }
                }
            }
        }
        return out
    }

    /// Maximum-intensity projection through all slices of a plane, in display orientation.
    static func maximumProjection(_ volume: Volume, geometry g: PlaneGeometry) -> [Float] {
        let w = g.width, h = g.height
        var out = [Float](repeating: -Float.greatestFiniteMagnitude, count: w * h)
        volume.voxels.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                for s in 0..<g.sliceCount {
                    let (start, dc, dr) = g.walk(slice: s)
                    for row in 0..<h {
                        var i = start + row * dr
                        let o = row * w
                        for col in 0..<w {
                            let v = src[i]
                            if v > dst[o + col] { dst[o + col] = v }
                            i += dc
                        }
                    }
                }
            }
        }
        return out
    }

    /// Extracts one slice of a label volume in display orientation.
    static func labelSlice(_ labels: [UInt8], geometry g: PlaneGeometry, index: Int) -> [UInt8] {
        let w = g.width, h = g.height
        var out = [UInt8](repeating: 0, count: w * h)
        let s = min(max(index, 0), g.sliceCount - 1)
        let (start, dc, dr) = g.walk(slice: s)
        labels.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                for row in 0..<h {
                    var i = start + row * dr
                    let o = row * w
                    for col in 0..<w {
                        dst[o + col] = src[i]
                        i += dc
                    }
                }
            }
        }
        return out
    }

    /// Label overlay settings for `image(...)`.
    struct Overlay {
        var labels: [UInt8]
        /// RGBX colour per label index (256 entries); 0 alpha byte = hidden.
        var palette: [UInt32]
        var opacity: Float
        /// Darken everything outside the labelled region (skull-stripped look).
        var hideOutside: Bool
    }

    /// Continuous overlay such as an fMRI statistics map: warm colours for positive values,
    /// cool colours for negative ones, transparent below the threshold.
    struct StatOverlay {
        var values: [Float]
        var threshold: Float
        var maxAbs: Float
        var opacity: Float
    }

    /// Converts scalar values to an RGB image through a window and colormap, optionally blending overlays.
    static func image(_ values: [Float], width: Int, height: Int, window: WindowLevel,
                      colormap: Colormap, invert: Bool = false, overlay: Overlay? = nil,
                      extraOverlay: Overlay? = nil, stat: StatOverlay? = nil) -> CGImage? {
        guard width > 0, height > 0, values.count == width * height else { return nil }
        let lut = colormap.lut
        let low = window.low
        let scale = 255 / max(window.width, 1e-6)
        var pixels = [UInt32](repeating: 0, count: width * height)
        values.withUnsafeBufferPointer { src in
            pixels.withUnsafeMutableBufferPointer { dst in
                for i in 0..<src.count {
                    let v = src[i]
                    var t = v.isFinite ? (v - low) * scale : 0
                    t = min(max(t, 0), 255)
                    var index = Int(t)
                    if invert { index = 255 - index }
                    dst[i] = lut[index]
                }
            }
        }
        if let stat, stat.values.count == pixels.count { blend(&pixels, stat: stat) }
        if let extraOverlay, extraOverlay.labels.count == pixels.count { blend(&pixels, overlay: extraOverlay) }
        if let overlay, overlay.labels.count == pixels.count { blend(&pixels, overlay: overlay) }
        let data = pixels.withUnsafeBufferPointer { Data(buffer: $0) }
        guard let provider = CGDataProvider(data: data as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(
            width: width, height: height,
            bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )
    }

    private static func blend(_ pixels: inout [UInt32], overlay: Overlay) {
        let a = min(max(overlay.opacity, 0), 1)
        let palette = overlay.palette
        for i in 0..<pixels.count {
            let label = Int(overlay.labels[i])
            let base = pixels[i]
            var r = Float(base & 0xFF), g = Float((base >> 8) & 0xFF), b = Float((base >> 16) & 0xFF)
            if label == 0 {
                guard overlay.hideOutside else { continue }
                r *= 0.12; g *= 0.12; b *= 0.12
            } else {
                let c = palette[label]
                guard (c >> 24) != 0 else { continue }
                r += (Float(c & 0xFF) - r) * a
                g += (Float((c >> 8) & 0xFF) - g) * a
                b += (Float((c >> 16) & 0xFF) - b) * a
            }
            pixels[i] = UInt32(r) | UInt32(g) << 8 | UInt32(b) << 16 | 0xFF00_0000
        }
    }

    private static func blend(_ pixels: inout [UInt32], stat: StatOverlay) {
        let a = min(max(stat.opacity, 0), 1)
        let span = max(stat.maxAbs - stat.threshold, 1e-6)
        for i in 0..<pixels.count {
            let v = stat.values[i]
            guard v.isFinite, abs(v) > stat.threshold, abs(v) > 0 else { continue }
            let t = min((abs(v) - stat.threshold) / span, 1)
            // positive: red → yellow; negative: blue → cyan
            let (cr, cg, cb): (Float, Float, Float) = v > 0 ? (255, 40 + 215 * t, 20 * t) : (20 * t, 90 + 165 * t, 255)
            let base = pixels[i]
            let r = Float(base & 0xFF), g = Float((base >> 8) & 0xFF), b = Float((base >> 16) & 0xFF)
            let nr = r + (cr - r) * a, ng = g + (cg - g) * a, nb = b + (cb - b) * a
            pixels[i] = UInt32(nr) | UInt32(ng) << 8 | UInt32(nb) << 16 | 0xFF00_0000
        }
    }

    /// 8-bit grayscale image with min–max scaling, used for text recognition.
    static func grayscale(_ values: [Float], width: Int, height: Int) -> CGImage? {
        var lo = Float.greatestFiniteMagnitude, hi = -Float.greatestFiniteMagnitude
        for v in values where v.isFinite { lo = min(lo, v); hi = max(hi, v) }
        if hi <= lo { hi = lo + 1 }
        return image(values, width: width, height: height, window: WindowLevel(low: lo, high: hi), colormap: .gray)
    }

    /// Redraws an image into a bitmap of the given pixel size.
    static func resample(_ image: CGImage, width: Int, height: Int, smooth: Bool) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.interpolationQuality = smooth ? .high : .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }
}
