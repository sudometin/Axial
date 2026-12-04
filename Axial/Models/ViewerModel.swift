import SwiftUI
import CoreGraphics

@MainActor
@Observable
final class ViewerModel {
    let volume: Volume
    var cursor: Voxel
    var hover: Voxel?
    var window: WindowLevel
    var colormap: Colormap = .gray
    var radiological = false
    var showCrosshair = true
    var smooth = true
    var showSensitiveInfo = false
    var maximizedPlane: Plane?
    var projectionPlane: Plane = .coronal

    // Segmentation
    var segmentation: LabelMap?
    var isSegmenting = false
    var segmentationStatus = ""
    var segmentationError: String?
    var showOverlay = true
    var overlayOpacity: Double = 0.45
    var skullStripped = false
    var hiddenLabels: Set<UInt8> = []
    @ObservationIgnored private var segmentationTask: Task<Void, Never>?

    @ObservationIgnored private var projectionCache: [String: [Float]] = [:]

    // 4-D playback
    var frame = 0
    var isPlaying = false
    var playbackFPS: Double = 8
    @ObservationIgnored var playTask: Task<Void, Never>?

    // SliceMeasurement tools
    var tool: ViewerTool = .navigate
    var measurements: [SliceMeasurement] = []
    var draft: SliceMeasurement?

    // Overlay loaded from a file
    var fileOverlay: FileOverlay?
    var showFileOverlay = true
    var fileOverlayOpacity: Double = 0.7
    var fileOverlayThreshold: Float = 0
    var isLoadingOverlay = false

    // Side-by-side comparison with another open scan
    var comparePartner: ViewerModel?
    var comparePlane: Plane = .axial

    // Fourth tile: projection or 3-D surface
    var fourthTile: FourthTile = .projection
    var maximizedFourthTile = false
    var surface: SurfaceScene?
    var isBuildingSurface = false
    var highlightedLabel: UInt8?

    init(volume: Volume) {
        self.volume = volume
        self.cursor = volume.center
        self.window = volume.presetWindow ?? volume.autoWindow
    }

    func geometry(_ plane: Plane) -> PlaneGeometry {
        PlaneGeometry(volume: volume, plane: plane, radiological: radiological)
    }

    /// Voxels of the frame being shown (4-D images), otherwise the volume itself.
    var currentVoxels: [Float] {
        guard let series = volume.timeSeries, frame > 0, frame < series.count else { return volume.voxels }
        return series.frames[frame]
    }

    func value(at v: Voxel) -> Float { currentVoxels[volume.index(v.x, v.y, v.z)] }

    func image(_ plane: Plane) -> CGImage? {
        let g = geometry(plane)
        let index = g.sliceIndex(of: cursor)
        let values = SliceRenderer.slice(currentVoxels, geometry: g, index: index)
        return SliceRenderer.image(values, width: g.width, height: g.height, window: window,
                                   colormap: colormap, invert: volume.invert,
                                   overlay: overlay(g, slice: index),
                                   extraOverlay: fileLabelOverlay(g, slice: index),
                                   stat: fileStatOverlay(g, slice: index))
    }

    func overlay(_ g: PlaneGeometry, slice: Int) -> SliceRenderer.Overlay? {
        guard let segmentation, showOverlay || skullStripped else { return nil }
        return SliceRenderer.Overlay(
            labels: SliceRenderer.labelSlice(segmentation.labels, geometry: g, index: slice),
            palette: palette(for: segmentation.model),
            opacity: showOverlay ? Float(overlayOpacity) : 0,
            hideOutside: skullStripped
        )
    }

    private func palette(for model: SegmentationModel) -> [UInt32] {
        var palette = [UInt32](repeating: 0, count: 256)
        for label in model.labels where !hiddenLabels.contains(label.index) {
            palette[Int(label.index)] = UInt32(label.r) | UInt32(label.g) << 8 | UInt32(label.b) << 16 | 0xFF00_0000
        }
        return palette
    }

    // MARK: Segmentation

    func segment(with model: SegmentationModel) {
        guard !isSegmenting else { return }
        isSegmenting = true
        segmentationError = nil
        segmentationStatus = "Preparing…"
        let volume = self.volume
        segmentationTask = Task {
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try await Segmenter.run(volume, model: model) { status in
                        Task { @MainActor in self.segmentationStatus = status }
                    }
                }.value
                withAnimation(.easeOut(duration: 0.3)) {
                    segmentation = result
                    hiddenLabels = []
                    showOverlay = true
                    skullStripped = false
                }
            } catch {
                segmentationError = error.localizedDescription
            }
            isSegmenting = false
        }
    }

    func clearSegmentation() {
        withAnimation { segmentation = nil; skullStripped = false; highlightedLabel = nil }
    }

    /// Moves the crosshair to the centre of a structure.
    func locate(_ label: UInt8) {
        guard let centre = segmentation?.centroids[Int(label)] else { return }
        // The centroid can fall outside a curved structure; snap to the nearest voxel that has the label.
        cursor = nearestVoxel(of: label, to: centre) ?? centre
        highlightedLabel = label
        refreshSurfaceAppearance()
    }

    private func nearestVoxel(of label: UInt8, to centre: Voxel) -> Voxel? {
        guard let labels = segmentation?.labels else { return nil }
        let v = volume
        if labels[v.index(centre.x, centre.y, centre.z)] == label { return centre }
        for radius in 1...24 {
            var best: (Voxel, Int)?
            for dz in -radius...radius {
                for dy in -radius...radius {
                    for dx in -radius...radius where max(abs(dx), abs(dy), abs(dz)) == radius {
                        let p = Voxel(x: centre.x + dx, y: centre.y + dy, z: centre.z + dz)
                        guard p.x >= 0, p.y >= 0, p.z >= 0, p.x < v.nx, p.y < v.ny, p.z < v.nz,
                              labels[v.index(p.x, p.y, p.z)] == label else { continue }
                        let d = dx * dx + dy * dy + dz * dz
                        if best == nil || d < best!.1 { best = (p, d) }
                    }
                }
            }
            if let best { return best.0 }
        }
        return nil
    }

    /// The structure under a voxel, if any.
    func structure(at voxel: Voxel) -> (label: SegmentLabel, volumeML: Double)? {
        guard let seg = segmentation else { return nil }
        let index = seg.labels[volume.index(voxel.x, voxel.y, voxel.z)]
        guard index != 0, let label = seg.label(at: index) else { return nil }
        return (label, seg.volumeML(index))
    }

    func showAllLabels() { hiddenLabels = []; refreshSurfaceAppearance() }

    func hideAllLabels() {
        hiddenLabels = Set(segmentation?.model.labels.map(\.index) ?? [])
        refreshSurfaceAppearance()
    }

    func toggle(_ label: UInt8) {
        if hiddenLabels.contains(label) { hiddenLabels.remove(label) } else { hiddenLabels.insert(label) }
        refreshSurfaceAppearance()
    }

    /// Writes the label map as NIfTI with the image's geometry.
    func exportSegmentation(to url: URL) throws {
        guard let segmentation else { return }
        let labelVolume = Volume(name: volume.name, kind: .nifti, dims: [volume.nx, volume.ny, volume.nz],
                                 spacing: volume.spacing, affine: volume.affine,
                                 voxels: segmentation.labels.map { Float($0) })
        try NIfTI.write(labelVolume, to: url)
    }

    /// Volume per structure as CSV.
    func segmentationCSV() -> String {
        guard let segmentation else { return "" }
        var csv = "label,name,hemisphere,voxels,volume_ml\n"
        for label in segmentation.model.labels {
            let n = segmentation.counts[Int(label.index)]
            csv += "\(label.index),\"\(label.name)\",\(label.hemisphere.rawValue),\(n),\(String(format: "%.3f", Double(n) * segmentation.voxelVolumeML))\n"
        }
        return csv
    }

    func projectionImage() -> CGImage? {
        let g = geometry(projectionPlane)
        let key = "\(projectionPlane.rawValue)-\(radiological)"
        let values: [Float]
        if let cached = projectionCache[key] {
            values = cached
        } else {
            values = SliceRenderer.maximumProjection(volume, geometry: g)
            projectionCache[key] = values
        }
        return SliceRenderer.image(values, width: g.width, height: g.height, window: window,
                                   colormap: colormap, invert: volume.invert)
    }

    // MARK: Interaction

    func select(_ plane: Plane, col: Int, row: Int) {
        cursor = volume.clamp(geometry(plane).voxel(col: col, row: row, base: cursor))
    }

    func setSlice(_ plane: Plane, to index: Int) {
        let g = geometry(plane)
        cursor = g.moving(cursor, toSlice: min(max(index, 0), g.sliceCount - 1))
    }

    /// Which planes the horizontal and vertical crosshair lines in `plane` represent.
    func crosshairPlanes(_ plane: Plane) -> (horizontal: Plane, vertical: Plane) {
        switch plane {
        case .axial: return (horizontal: .coronal, vertical: .sagittal)
        case .coronal: return (horizontal: .axial, vertical: .sagittal)
        case .sagittal: return (horizontal: .axial, vertical: .coronal)
        }
    }

    // MARK: Window presets

    struct WindowPreset: Identifiable {
        var id: String { name }
        let name: String
        let window: WindowLevel
    }

    var windowPresets: [WindowPreset] {
        var presets = [
            WindowPreset(name: "Auto", window: volume.autoWindow),
            WindowPreset(name: "High Contrast", window: WindowLevel(center: volume.autoWindow.center,
                                                                     width: volume.autoWindow.width * 0.55)),
            WindowPreset(name: "Full Range", window: WindowLevel(low: volume.minValue, high: volume.maxValue)),
        ]
        if let scanner = volume.presetWindow {
            presets.append(WindowPreset(name: "Scanner", window: scanner))
        }
        if volume.modality == "CT" {
            presets += [
                WindowPreset(name: "Brain", window: WindowLevel(center: 40, width: 80)),
                WindowPreset(name: "Subdural", window: WindowLevel(center: 75, width: 215)),
                WindowPreset(name: "Soft Tissue", window: WindowLevel(center: 50, width: 400)),
                WindowPreset(name: "Bone", window: WindowLevel(center: 600, width: 2800)),
            ]
        }
        return presets
    }

    func isCurrent(_ preset: WindowPreset) -> Bool {
        abs(preset.window.center - window.center) < 1e-3 * max(abs(window.width), 1)
            && abs(preset.window.width - window.width) < 1e-3 * max(abs(window.width), 1)
    }

    func scroll(_ plane: Plane, by delta: Int) {
        let g = geometry(plane)
        let s = min(max(g.sliceIndex(of: cursor) + delta, 0), g.sliceCount - 1)
        cursor = g.moving(cursor, toSlice: s)
    }

    func updateHover(_ plane: Plane, pixel: (Int, Int)?) {
        guard let pixel else { hover = nil; return }
        hover = volume.clamp(geometry(plane).voxel(col: pixel.0, row: pixel.1, base: cursor))
    }

    func adjustWindow(dx: CGFloat, dy: CGFloat) {
        let sensitivity = max(volume.maxValue - volume.minValue, 1e-3) / 500
        window = WindowLevel(
            center: window.center - Float(dy) * sensitivity,
            width: max(window.width + Float(dx) * sensitivity, sensitivity)
        )
    }

    func resetWindow() { window = volume.presetWindow ?? volume.autoWindow }
    func autoWindow() { window = volume.autoWindow }
    func fullRangeWindow() { window = WindowLevel(low: volume.minValue, high: volume.maxValue) }

    func toggleMaximized(_ plane: Plane) {
        maximizedPlane = maximizedPlane == nil ? plane : nil
    }

    // MARK: Snapshot

    /// The current slice at its true physical aspect ratio, about 1024 px on the long side.
    func snapshot(_ plane: Plane) -> CGImage? {
        guard let image = image(plane) else { return nil }
        let size = geometry(plane).physicalSize
        let scale = 1024 / max(size.width, size.height)
        return SliceRenderer.resample(image, width: max(Int(size.width * scale), 1),
                                      height: max(Int(size.height * scale), 1), smooth: smooth)
    }
}
