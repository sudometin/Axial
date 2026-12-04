import SwiftUI
import CoreGraphics
import AppKit
import Metal

// MARK: - Types

enum ViewerTool: String, CaseIterable, Identifiable {
    case navigate = "Navigate"
    case ruler = "Ruler"
    case roi = "ROI"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .navigate: "cursorarrow"
        case .ruler: "ruler"
        case .roi: "circle.dashed"
        }
    }

    var help: String {
        switch self {
        case .navigate: "Navigate: click to move the crosshair (N)"
        case .ruler: "Ruler: drag to measure a distance (R)"
        case .roi: "Region of interest: drag out a circle for statistics (O)"
        }
    }
}

/// A ruler or circular ROI drawn on one slice of one plane. Points are voxels on that slice.
struct SliceMeasurement: Identifiable, Equatable {
    enum Kind: Equatable { case ruler, roi }

    let id = UUID()
    let kind: Kind
    let plane: Plane
    let slice: Int
    var start: Voxel
    var end: Voxel
}

struct ROIStats {
    let mean: Double
    let sd: Double
    let min: Float
    let max: Float
    let areaMM2: Double
    let pixels: Int
}

enum FourthTile: Equatable {
    case projection
    case surface
}

/// An overlay image loaded from a file and resampled onto the base volume's grid.
struct FileOverlay {
    let name: String
    let values: [Float]
    let isLabelMap: Bool
    let maxAbs: Float
    /// Label colours (labels only); 256 RGBX entries.
    let palette: [UInt32]
    let labelCount: Int
}

// MARK: - 4-D playback

extension ViewerModel {
    var frameCount: Int { volume.timeSeries?.count ?? 1 }

    func setFrame(_ index: Int) {
        frame = min(max(index, 0), frameCount - 1)
    }

    func togglePlayback() {
        if isPlaying {
            isPlaying = false
            playTask?.cancel()
            playTask = nil
            return
        }
        guard frameCount > 1 else { return }
        isPlaying = true
        playTask = Task { [weak self] in
            while let self, self.isPlaying, !Task.isCancelled {
                self.frame = (self.frame + 1) % self.frameCount
                let delay = 1.0 / max(self.playbackFPS, 1)
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
    }

    /// The signal of one voxel over time.
    func timeCourse(at v: Voxel) -> [Float] {
        guard let series = volume.timeSeries else { return [] }
        let i = volume.index(v.x, v.y, v.z)
        return series.frames.map { $0[i] }
    }
}

// MARK: - Measurements

extension ViewerModel {
    func beginMeasurement(_ plane: Plane, col: Int, row: Int) {
        let g = geometry(plane)
        let v = volume.clamp(g.voxel(col: col, row: row, base: cursor))
        draft = SliceMeasurement(kind: tool == .roi ? .roi : .ruler, plane: plane, slice: g.sliceIndex(of: cursor), start: v, end: v)
    }

    func updateMeasurement(_ plane: Plane, col: Int, row: Int) {
        guard var d = draft, d.plane == plane else { return }
        d.end = volume.clamp(geometry(plane).voxel(col: col, row: row, base: cursor))
        draft = d
    }

    func endMeasurement() {
        guard let d = draft else { return }
        draft = nil
        if d.start != d.end { measurements.append(d) }
    }

    func deleteMeasurement(_ id: UUID) { measurements.removeAll { $0.id == id } }
    func clearMeasurements() { measurements = []; draft = nil }

    func lengthMM(_ m: SliceMeasurement) -> Double {
        let a = volume.world(m.start), b = volume.world(m.end)
        return ((a[0] - b[0]) * (a[0] - b[0]) + (a[1] - b[1]) * (a[1] - b[1]) + (a[2] - b[2]) * (a[2] - b[2])).squareRoot()
    }

    /// Mean, SD, range and area inside a circular ROI (radius = start→end distance, in mm, in-plane).
    func roiStats(_ m: SliceMeasurement) -> ROIStats? {
        let g = geometry(m.plane)
        let values = SliceRenderer.slice(currentVoxels, geometry: g, index: m.slice)
        let sx = volume.spacing[g.horizontalAxis], sy = volume.spacing[g.verticalAxis]
        let c = g.pixel(for: m.start)
        let radius = lengthMM(m)
        guard radius > 0 else { return nil }
        var sum = 0.0, sumSq = 0.0, n = 0
        var lo = Float.greatestFiniteMagnitude, hi = -Float.greatestFiniteMagnitude
        let rx = Int((radius / sx).rounded(.up)), ry = Int((radius / sy).rounded(.up))
        for row in max(0, c.row - ry)...min(g.height - 1, c.row + ry) {
            for col in max(0, c.col - rx)...min(g.width - 1, c.col + rx) {
                let dx = Double(col - c.col) * sx, dy = Double(row - c.row) * sy
                guard dx * dx + dy * dy <= radius * radius else { continue }
                let v = values[row * g.width + col]
                sum += Double(v); sumSq += Double(v) * Double(v); n += 1
                lo = Swift.min(lo, v); hi = Swift.max(hi, v)
            }
        }
        guard n > 0 else { return nil }
        let mean = sum / Double(n)
        let sd = (Swift.max(sumSq / Double(n) - mean * mean, 0)).squareRoot()
        return ROIStats(mean: mean, sd: sd, min: lo, max: hi, areaMM2: Double(n) * sx * sy, pixels: n)
    }

    /// Annotations to draw on a plane at the current slice, in image-pixel coordinates.
    func annotations(for plane: Plane) -> [SliceAnnotation] {
        let g = geometry(plane)
        let slice = g.sliceIndex(of: cursor)
        var items = measurements.filter { $0.plane == plane && $0.slice == slice }
        if let draft, draft.plane == plane { items.append(draft) }
        return items.map { m -> SliceAnnotation in
            let a = g.pixel(for: m.start), b = g.pixel(for: m.end)
            let p0 = CGPoint(x: Double(a.col) + 0.5, y: Double(a.row) + 0.5)
            let p1 = CGPoint(x: Double(b.col) + 0.5, y: Double(b.row) + 0.5)
            switch m.kind {
            case .ruler:
                return SliceAnnotation(kind: .line, p0: p0, p1: p1, radiusPx: .zero,
                                       text: String(format: "%.1f mm", lengthMM(m)))
            case .roi:
                let r = lengthMM(m)
                let radius = CGSize(width: r / volume.spacing[g.horizontalAxis], height: r / volume.spacing[g.verticalAxis])
                var text = String(format: "r %.1f mm", r)
                if let s = roiStats(m) {
                    text = String(format: "μ %@ ± %@ · %.0f mm²", NumberFormat.value(Float(s.mean)), NumberFormat.value(Float(s.sd)), s.areaMM2)
                }
                return SliceAnnotation(kind: .circle, p0: p0, p1: p1, radiusPx: radius, text: text)
            }
        }
    }
}

// MARK: - File overlays

extension ViewerModel {
    func loadOverlay(from url: URL) {
        isLoadingOverlay = true
        let base = volume
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> Result<FileOverlay, Error> in
                Result { try OverlayLoader.load(url, onto: base) }
            }.value
            isLoadingOverlay = false
            switch result {
            case .success(let overlay):
                withAnimation {
                    fileOverlay = overlay
                    showFileOverlay = true
                    fileOverlayThreshold = overlay.isLabelMap ? 0 : overlay.maxAbs * 0.3
                }
            case .failure(let error):
                segmentationError = "Overlay: \(error.localizedDescription)"
            }
        }
    }

    func fileLabelOverlay(_ g: PlaneGeometry, slice: Int) -> SliceRenderer.Overlay? {
        guard let o = fileOverlay, o.isLabelMap, showFileOverlay else { return nil }
        let labels = SliceRenderer.slice(o.values, geometry: g, index: slice).map { UInt8(clamping: Int($0.rounded())) }
        return SliceRenderer.Overlay(labels: labels, palette: o.palette, opacity: Float(fileOverlayOpacity), hideOutside: false)
    }

    func fileStatOverlay(_ g: PlaneGeometry, slice: Int) -> SliceRenderer.StatOverlay? {
        guard let o = fileOverlay, !o.isLabelMap, showFileOverlay else { return nil }
        return SliceRenderer.StatOverlay(values: SliceRenderer.slice(o.values, geometry: g, index: slice),
                                         threshold: fileOverlayThreshold, maxAbs: o.maxAbs,
                                         opacity: Float(fileOverlayOpacity))
    }

    func overlayValue(at v: Voxel) -> Float? {
        guard let o = fileOverlay else { return nil }
        return o.values[volume.index(v.x, v.y, v.z)]
    }
}

enum OverlayLoader {
    struct NoImage: LocalizedError { var errorDescription: String? { "No image found in that file." } }

    /// Loads a NIfTI or DICOM image and resamples it onto `base` using world (mm) coordinates.
    static func load(_ url: URL, onto base: Volume) throws -> FileOverlay {
        let outcome = VolumeLoader.load([url])
        guard let source = outcome.volumes.first else {
            if let message = outcome.errors.first { throw NSError(domain: "Axial", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
            throw NoImage()
        }
        // Integer values in 0…255 with few distinct values → label map.
        var distinct = Set<Int>()
        var isLabel = source.minValue >= 0 && source.maxValue <= 255
        if isLabel {
            for v in source.voxels {
                if v != v.rounded() { isLabel = false; break }
                distinct.insert(Int(v))
                if distinct.count > 256 { isLabel = false; break }
            }
        }
        let values = resample(source, onto: base, nearest: isLabel)
        var maxAbs: Float = 0
        for v in values where v.isFinite { maxAbs = max(maxAbs, abs(v)) }

        var palette = [UInt32](repeating: 0, count: 256)
        if isLabel {
            for label in 1..<256 {
                // Golden-angle hues give neighbouring labels distinct colours.
                let color = NSColor(hue: CGFloat(Double(label) * 0.618034).truncatingRemainder(dividingBy: 1),
                                    saturation: 0.75, brightness: 0.95, alpha: 1)
                let c = color.usingColorSpace(.sRGB) ?? color
                palette[label] = UInt32(c.redComponent * 255) | UInt32(c.greenComponent * 255) << 8
                    | UInt32(c.blueComponent * 255) << 16 | 0xFF00_0000
            }
        }
        return FileOverlay(name: url.lastPathComponent, values: values, isLabelMap: isLabel,
                           maxAbs: max(maxAbs, 1e-6), palette: palette, labelCount: distinct.subtracting([0]).count)
    }

    /// Samples `source` at the world position of every voxel of `base`.
    static func resample(_ source: Volume, onto base: Volume, nearest: Bool) -> [Float] {
        let inv = source.inverseAffine
        var out = [Float](repeating: 0, count: base.voxels.count)
        let nx = base.nx, ny = base.ny, nz = base.nz
        let snx = source.nx, sny = source.ny, snz = source.nz, snxy = snx * sny
        out.withUnsafeMutableBufferPointer { buffer in
            let dst = buffer
            source.voxels.withUnsafeBufferPointer { src in
                DispatchQueue.concurrentPerform(iterations: nz) { z in
                    for y in 0..<ny {
                        for x in 0..<nx {
                            let w = base.affine.apply([Double(x), Double(y), Double(z)])
                            let p = inv.apply(w)
                            let o = x + nx * (y + ny * z)
                            if nearest {
                                let i = Int(p[0].rounded()), j = Int(p[1].rounded()), k = Int(p[2].rounded())
                                guard i >= 0, j >= 0, k >= 0, i < snx, j < sny, k < snz else { continue }
                                dst[o] = src[i + j * snx + k * snxy]
                            } else {
                                let fx = p[0], fy = p[1], fz = p[2]
                                let i = Int(fx.rounded(.down)), j = Int(fy.rounded(.down)), k = Int(fz.rounded(.down))
                                guard i >= 0, j >= 0, k >= 0, i < snx, j < sny, k < snz else { continue }
                                let i1 = Swift.min(i + 1, snx - 1), j1 = Swift.min(j + 1, sny - 1), k1 = Swift.min(k + 1, snz - 1)
                                let dx = Float(fx - Double(i)), dy = Float(fy - Double(j)), dz = Float(fz - Double(k))
                                func at(_ a: Int, _ b: Int, _ c: Int) -> Float { src[a + b * snx + c * snxy] }
                                let c00 = at(i, j, k) * (1 - dx) + at(i1, j, k) * dx
                                let c10 = at(i, j1, k) * (1 - dx) + at(i1, j1, k) * dx
                                let c01 = at(i, j, k1) * (1 - dx) + at(i1, j, k1) * dx
                                let c11 = at(i, j1, k1) * (1 - dx) + at(i1, j1, k1) * dx
                                dst[o] = (c00 * (1 - dy) + c10 * dy) * (1 - dz) + (c01 * (1 - dy) + c11 * dy) * dz
                            }
                        }
                    }
                }
            }
        }
        return out
    }
}

// MARK: - Comparison

extension ViewerModel {
    func startComparison(with partner: ViewerModel) {
        withAnimation(.snappy(duration: 0.25)) {
            comparePartner = partner
            comparePlane = maximizedPlane ?? .axial
        }
        syncPartner()
    }

    func endComparison() {
        withAnimation(.snappy(duration: 0.25)) { comparePartner = nil }
    }

    /// Moves the partner's crosshair to the same world position as ours.
    func syncPartner() {
        guard let partner = comparePartner else { return }
        let target = partner.volume.voxel(atWorld: volume.world(cursor))
        if partner.cursor != target { partner.cursor = target }
    }

    /// Moves our crosshair to the partner's world position.
    func syncFromPartner() {
        guard let partner = comparePartner else { return }
        let target = volume.voxel(atWorld: partner.volume.world(partner.cursor))
        if cursor != target { cursor = target }
    }
}

// MARK: - Volume helpers

extension Volume {
    var inverseAffine: Affine {
        let m = affine.m
        let det = m[0][0] * (m[1][1] * m[2][2] - m[1][2] * m[2][1])
            - m[0][1] * (m[1][0] * m[2][2] - m[1][2] * m[2][0])
            + m[0][2] * (m[1][0] * m[2][1] - m[1][1] * m[2][0])
        let d = abs(det) > 1e-12 ? det : 1
        let r0: [Double] = [(m[1][1] * m[2][2] - m[1][2] * m[2][1]) / d, (m[0][2] * m[2][1] - m[0][1] * m[2][2]) / d, (m[0][1] * m[1][2] - m[0][2] * m[1][1]) / d]
        let r1: [Double] = [(m[1][2] * m[2][0] - m[1][0] * m[2][2]) / d, (m[0][0] * m[2][2] - m[0][2] * m[2][0]) / d, (m[0][2] * m[1][0] - m[0][0] * m[1][2]) / d]
        let r2: [Double] = [(m[1][0] * m[2][1] - m[1][1] * m[2][0]) / d, (m[0][1] * m[2][0] - m[0][0] * m[2][1]) / d, (m[0][0] * m[1][1] - m[0][1] * m[1][0]) / d]
        let t = [m[0][3], m[1][3], m[2][3]]
        let rows = [r0, r1, r2]
        let translation = rows.map { -($0[0] * t[0] + $0[1] * t[1] + $0[2] * t[2]) }
        return Affine(m: (0..<3).map { rows[$0] + [translation[$0]] })
    }

    func voxel(atWorld w: [Double]) -> Voxel {
        let p = inverseAffine.apply(w)
        return clamp(Voxel(x: Int(p[0].rounded()), y: Int(p[1].rounded()), z: Int(p[2].rounded())))
    }
}

// MARK: - 3-D surface

extension ViewerModel {
    /// Builds the 3-D view: the segmentation's structures if there is one, else the head surface.
    func buildSurface() {
        guard !isBuildingSurface, !volume.isTwoDimensional else { return }
        isBuildingSurface = true
        let volume = self.volume
        let voxels = currentVoxels
        let seg = segmentation
        Task {
            let built = await Task.detached(priority: .userInitiated) { () -> SurfaceScene in
                if let seg {
                    let meshes = SurfaceBuilder.labelMeshes(labels: seg.labels, volume: volume)
                    var colors: [UInt8: NSColor] = [:]
                    for label in seg.model.labels {
                        colors[label.index] = seg.model == .brainMask
                            ? NSColor(red: 0.93, green: 0.74, blue: 0.72, alpha: 1)
                            : NSColor(red: CGFloat(label.r) / 255, green: CGFloat(label.g) / 255, blue: CGFloat(label.b) / 255, alpha: 1)
                    }
                    return SurfaceScene(meshes: meshes, colors: colors, title: seg.model.title)
                }
                let threshold = volume.autoWindow.low + 0.25 * volume.autoWindow.width
                let head = SurfaceBuilder.headMesh(voxels: voxels, volume: volume, threshold: threshold)
                return SurfaceScene(meshes: head.isEmpty ? [:] : [0: head],
                                    colors: [0: NSColor(red: 0.90, green: 0.82, blue: 0.76, alpha: 1)],
                                    title: "Head surface")
            }.value
            surface = built
            refreshSurfaceAppearance()
            isBuildingSurface = false
        }
    }

    func refreshSurfaceAppearance() {
        surface?.update(hidden: hiddenLabels, highlighted: highlightedLabel)
    }

    func exportSTL(to url: URL) throws {
        guard let surface else { return }
        try STLWriter.write(surface.visibleMeshes(hidden: hiddenLabels), to: url)
    }

    /// A display-ready image of any slice (used for video export).
    func image(_ plane: Plane, slice: Int) -> CGImage? {
        let g = geometry(plane)
        let values = SliceRenderer.slice(currentVoxels, geometry: g, index: slice)
        return SliceRenderer.image(values, width: g.width, height: g.height, window: window,
                                   colormap: colormap, invert: volume.invert,
                                   overlay: overlay(g, slice: slice),
                                   extraOverlay: fileLabelOverlay(g, slice: slice),
                                   stat: fileStatOverlay(g, slice: slice))
    }
}

// MARK: - Video export

extension ViewerModel {
    /// Sweeps through every slice of a plane (or the 4-D frames, when `throughTime` is true).
    func exportSliceVideo(_ plane: Plane, throughTime: Bool, fps: Int, to url: URL,
                          progress: @escaping (Double) -> Void) async throws {
        let g = geometry(plane)
        let phys = g.physicalSize
        let scale = 1080 / max(phys.width, phys.height)
        let size = CGSize(width: max(phys.width * scale, 720), height: max(phys.height * scale, 720))
        let writer = try VideoWriter(url: url, size: size, fps: fps)
        let savedFrame = frame
        defer { frame = savedFrame }
        let slice = g.sliceIndex(of: cursor)
        let count = throughTime ? frameCount : g.sliceCount
        for i in 0..<count {
            let image: CGImage?
            let caption: String
            if throughTime {
                frame = i
                image = self.image(plane, slice: slice)
                caption = "\(volume.name) · \(plane.rawValue) · t \(i + 1)/\(count)"
            } else {
                image = self.image(plane, slice: i)
                caption = "\(volume.name) · \(plane.rawValue) \(i + 1)/\(count)"
            }
            if let image {
                let big = SliceRenderer.resample(image, width: Int(phys.width * scale), height: Int(phys.height * scale), smooth: smooth) ?? image
                try writer.append(big, caption: caption)
            }
            progress(Double(i + 1) / Double(count))
            await Task.yield()
        }
        try await writer.finish()
    }

    /// A full turn of the 3-D view.
    func exportSpinVideo(fps: Int, seconds: Double, to url: URL, progress: @escaping (Double) -> Void) async throws {
        guard let surface else { return }
        let size = CGSize(width: 1080, height: 1080)
        let writer = try VideoWriter(url: url, size: size, fps: fps)
        let device = MTLCreateSystemDefaultDevice()
        let count = max(Int(Double(fps) * seconds), 2)
        for i in 0..<count {
            let angle = CGFloat(i) / CGFloat(count) * 2 * .pi
            if let image = surface.snapshot(angle: angle, size: size, device: device) {
                try writer.append(image, caption: "\(volume.name) · \(surface.title)")
            }
            progress(Double(i + 1) / Double(count))
            await Task.yield()
        }
        try await writer.finish()
    }
}
