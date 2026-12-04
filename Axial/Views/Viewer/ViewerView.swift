import SwiftUI
import AppKit
import SceneKit
import UniformTypeIdentifiers
import ImageIO

struct ViewerView: View {
    @Bindable var viewer: ViewerModel
    @Environment(AppModel.self) private var app
    @State private var showInspector = true
    @State private var appeared = false
    @State private var exportProgress: Double?
    @State private var exportLabel = ""

    var body: some View {
        content
            // idealWidth 0: the image grid must never widen the window and push the inspector off-screen
            .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            .padding(6)
            .padding(.bottom, viewer.volume.isTwoDimensional ? 0 : 52)
            .background(Theme.canvas)
            .overlay(alignment: .bottom) {
                if !viewer.volume.isTwoDimensional || viewer.frameCount > 1 {
                    ToolDock(viewer: viewer)
                        .padding(.bottom, 10)
                }
            }
            .overlay(alignment: .top) { statusPills }
            .animation(.easeOut(duration: 0.25), value: viewer.isSegmenting)
            .animation(.easeOut(duration: 0.25), value: exportProgress != nil)
            .opacity(appeared ? 1 : 0)
            .scaleEffect(appeared ? 1 : 0.985)
            .onAppear { withAnimation(.easeOut(duration: 0.35)) { appeared = true } }
            .navigationTitle(viewer.volume.name)
            .navigationSubtitle(subtitle)
            .inspector(isPresented: $showInspector) {
                InspectorView(viewer: viewer)
                    .inspectorColumnWidth(min: 290, ideal: 320, max: 420)
            }
            .toolbar { toolbar }
    }

    private var subtitle: String {
        var s = "\(viewer.volume.kind.rawValue) · \(viewer.volume.dimensionsDescription)"
        if viewer.frameCount > 1 { s += " × \(viewer.frameCount)" }
        return s
    }

    @ViewBuilder
    private var statusPills: some View {
        VStack(spacing: 6) {
            if viewer.isSegmenting {
                HUDPill {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small).tint(.white)
                        Text(viewer.segmentationStatus).foregroundStyle(.white)
                    }
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
            if let progress = exportProgress {
                HUDPill {
                    HStack(spacing: 8) {
                        ProgressView(value: progress).frame(width: 120).tint(Theme.accent)
                        Text(exportLabel).foregroundStyle(.white)
                    }
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .padding(.top, 14)
    }

    // MARK: Layout

    @ViewBuilder
    private var content: some View {
        if viewer.volume.isTwoDimensional {
            PlaneTile(viewer: viewer, plane: .axial)
        } else if let partner = viewer.comparePartner {
            HStack(spacing: 6) {
                PlaneTile(viewer: viewer, plane: viewer.comparePlane, caption: viewer.volume.name,
                          onCursorChange: { viewer.syncPartner() })
                PlaneTile(viewer: partner, plane: viewer.comparePlane, caption: partner.volume.name,
                          onCursorChange: { viewer.syncFromPartner() })
            }
            .transition(.opacity)
        } else if viewer.maximizedFourthTile {
            FourthTileView(viewer: viewer)
                .transition(.opacity)
        } else if let plane = viewer.maximizedPlane {
            PlaneTile(viewer: viewer, plane: plane)
                .transition(.opacity)
        } else {
            Grid(horizontalSpacing: 6, verticalSpacing: 6) {
                GridRow {
                    PlaneTile(viewer: viewer, plane: .axial)
                    PlaneTile(viewer: viewer, plane: .coronal)
                }
                GridRow {
                    PlaneTile(viewer: viewer, plane: .sagittal)
                    FourthTileView(viewer: viewer)
                }
            }
            .transition(.opacity)
        }
    }

    private var layoutSelection: Binding<Plane?> {
        Binding(
            get: { viewer.comparePartner != nil ? viewer.comparePlane : viewer.maximizedPlane },
            set: { plane in
                withAnimation(.snappy(duration: 0.25)) {
                    if viewer.comparePartner != nil {
                        viewer.comparePlane = plane ?? .axial
                    } else {
                        viewer.maximizedPlane = plane
                        viewer.maximizedFourthTile = false
                    }
                }
            }
        )
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup {
            if !viewer.volume.isTwoDimensional {
                Picker("Layout", selection: layoutSelection) {
                    Image(systemName: "square.grid.2x2").tag(Plane?.none)
                    ForEach(Plane.allCases) { plane in
                        Text(String(plane.rawValue.prefix(1))).tag(Plane?.some(plane))
                    }
                }
                .pickerStyle(.segmented)
                .help("Layout: all planes, or one plane. Double-click a view to toggle.")

                Menu {
                    ForEach(SegmentationModel.allCases) { model in
                        Button {
                            viewer.segment(with: model)
                        } label: {
                            Label(model.title, systemImage: model.symbol)
                        }
                    }
                    if viewer.segmentation != nil {
                        Divider()
                        Toggle("Show Overlay", isOn: $viewer.showOverlay)
                        Toggle("Skull-stripped View", isOn: $viewer.skullStripped)
                        Button("Clear Segmentation") { viewer.clearSegmentation() }
                    }
                } label: {
                    Label("AI Segmentation", systemImage: "sparkles")
                }
                .disabled(viewer.isSegmenting)
                .help("Segment the brain on this Mac's GPU")

                Button {
                    withAnimation(.snappy(duration: 0.3)) {
                        viewer.maximizedFourthTile.toggle()
                        viewer.maximizedPlane = nil
                        if viewer.maximizedFourthTile { viewer.fourthTile = .surface }
                    }
                } label: {
                    Label("3D", systemImage: "rotate.3d")
                }
                .help("Show the 3D view large")
            }

            Menu {
                Button("Load Overlay…") { loadOverlay() }
                if viewer.fileOverlay != nil {
                    Button("Remove Overlay") { withAnimation { viewer.fileOverlay = nil } }
                }
                Divider()
                Menu("Compare With") {
                    let others = app.volumes.filter { $0.id != viewer.volume.id && !$0.isTwoDimensional }
                    if others.isEmpty {
                        Text("Open another scan first")
                    }
                    ForEach(others) { other in
                        Button(other.name) {
                            if let partner = app.viewers[other.id] { viewer.startComparison(with: partner) }
                        }
                    }
                }
                if viewer.comparePartner != nil {
                    Button("Stop Comparing") { viewer.endComparison() }
                }
            } label: {
                Label("Tools", systemImage: "square.on.square")
            }
            .help("Overlays and side-by-side comparison")

            Menu {
                Section("Image") {
                    ForEach(viewer.volume.isTwoDimensional ? [Plane.axial] : Plane.allCases) { plane in
                        Button(viewer.volume.isTwoDimensional ? "Save Image (PNG)…" : "\(plane.rawValue) Slice (PNG)…") { saveSnapshot(plane) }
                    }
                }
                if !viewer.volume.isTwoDimensional {
                    Section("Video (MP4)") {
                        ForEach(Plane.allCases) { plane in
                            Button("\(plane.rawValue) Sweep…") { exportSweep(plane, throughTime: false) }
                        }
                        if viewer.frameCount > 1 {
                            Button("Time Series (Axial)…") { exportSweep(.axial, throughTime: true) }
                        }
                        Button("3D Turntable…") { exportSpin() }
                            .disabled(viewer.surface == nil)
                    }
                    Section("3D Printing") {
                        Button("Export Surface (STL)…") { exportSTL() }
                            .disabled(viewer.surface == nil)
                    }
                }
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
            }
            .disabled(exportProgress != nil)
            .help("Save images, videos and 3D models")

            if viewer.volume.kind == .dicom && !viewer.volume.sourceURLs.isEmpty {
                Button {
                    app.deidentify(viewer.volume)
                } label: {
                    Label("De-identify Series", systemImage: "checkmark.shield")
                }
                .help("Send this series to the de-identification tool")
            }

            Button {
                withAnimation { showInspector.toggle() }
            } label: {
                Label("Inspector", systemImage: "sidebar.trailing")
            }
            .help("Show or hide the inspector")
        }
    }

    // MARK: Actions

    private var baseName: String {
        viewer.volume.name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: " · ", with: "-")
    }

    private func savePanel(_ name: String, _ type: UTType) -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [type]
        panel.nameFieldStringValue = name
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func saveSnapshot(_ plane: Plane) {
        guard let image = viewer.snapshot(plane),
              let url = savePanel("\(baseName)-\(plane.rawValue.lowercased()).png", .png),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { return }
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
    }

    private func loadOverlay() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.message = "Choose a NIfTI image (mask, atlas or statistics map) or a DICOM series to overlay."
        if panel.runModal() == .OK, let url = panel.url { viewer.loadOverlay(from: url) }
    }

    private func exportSweep(_ plane: Plane, throughTime: Bool) {
        let suffix = throughTime ? "timeseries" : "\(plane.rawValue.lowercased())-sweep"
        guard let url = savePanel("\(baseName)-\(suffix).mp4", .mpeg4Movie) else { return }
        runExport(throughTime ? "Rendering time series…" : "Rendering \(plane.rawValue.lowercased()) sweep…", url: url) { progress in
            try await viewer.exportSliceVideo(plane, throughTime: throughTime, fps: throughTime ? 10 : 24, to: url, progress: progress)
        }
    }

    private func exportSpin() {
        guard let url = savePanel("\(baseName)-3d.mp4", .mpeg4Movie) else { return }
        runExport("Rendering 3D turntable…", url: url) { progress in
            try await viewer.exportSpinVideo(fps: 30, seconds: 8, to: url, progress: progress)
        }
    }

    private func exportSTL() {
        guard let url = savePanel("\(baseName).stl", UTType(filenameExtension: "stl") ?? .data) else { return }
        do {
            try viewer.exportSTL(to: url)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch {
            viewer.segmentationError = error.localizedDescription
        }
    }

    private func runExport(_ label: String, url: URL, _ work: @escaping (@escaping (Double) -> Void) async throws -> Void) {
        exportLabel = label
        exportProgress = 0
        Task {
            do {
                try await work { p in exportProgress = p }
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch {
                viewer.segmentationError = error.localizedDescription
            }
            exportProgress = nil
        }
    }
}

// MARK: - Tool dock

/// Floating controls at the bottom of the viewer: tools, 4-D playback, measurements.
struct ToolDock: View {
    @Bindable var viewer: ViewerModel

    var body: some View {
        HStack(spacing: 10) {
            if !viewer.volume.isTwoDimensional {
                HStack(spacing: 2) {
                    ForEach(ViewerTool.allCases) { tool in
                        Button {
                            withAnimation(.snappy(duration: 0.2)) { viewer.tool = tool }
                        } label: {
                            Image(systemName: tool.symbol)
                                .font(.system(size: 13, weight: .medium))
                                .frame(width: 30, height: 26)
                                .background(viewer.tool == tool ? Theme.accent.opacity(0.25) : Color.clear,
                                            in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                .foregroundStyle(viewer.tool == tool ? Theme.accent : Color.white.opacity(0.8))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(tool.help)
                    }
                }
                if !viewer.measurements.isEmpty {
                    Button {
                        withAnimation { viewer.clearMeasurements() }
                    } label: {
                        Label("\(viewer.measurements.count)", systemImage: "trash")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.8))
                    }
                    .buttonStyle(.plain)
                    .help("Remove all measurements")
                }
            }

            if viewer.frameCount > 1 {
                Divider().frame(height: 20)
                Button {
                    viewer.togglePlayback()
                } label: {
                    Image(systemName: viewer.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 26, height: 26)
                        .foregroundStyle(.white)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(viewer.isPlaying ? "Pause" : "Play through time")
                SliceScrubber(index: viewer.frame, count: viewer.frameCount, tint: Theme.accent) { viewer.setFrame($0) }
                    .frame(width: 180)
                Text("t \(viewer.frame + 1)/\(viewer.frameCount)")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.8))
                    .frame(minWidth: 64, alignment: .leading)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.1)))
        .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
        .environment(\.colorScheme, .dark)
    }
}

// MARK: - Tiles

/// One anatomical plane: the image, a floating label, a slice counter and a scrubber that appear on hover.
struct PlaneTile: View {
    let viewer: ViewerModel
    let plane: Plane
    var caption: String? = nil
    var onCursorChange: (() -> Void)? = nil
    @State private var isHovering = false

    var body: some View {
        let g = viewer.geometry(plane)
        let pixel = g.pixel(for: viewer.cursor)
        let is2D = viewer.volume.isTwoDimensional
        let slice = g.sliceIndex(of: viewer.cursor)
        let lines = viewer.crosshairPlanes(plane)
        let tint = Theme.color(plane)
        let drawing = viewer.tool != .navigate && !is2D

        SliceView(
            image: viewer.image(plane),
            physicalSize: g.physicalSize,
            pixelSize: CGSize(width: g.width, height: g.height),
            crosshair: viewer.showCrosshair && !is2D ? CGPoint(x: pixel.col, y: pixel.row) : nil,
            labels: is2D ? .none : g.labels,
            smooth: viewer.smooth,
            horizontalLineColor: Theme.nsColor(lines.horizontal),
            verticalLineColor: Theme.nsColor(lines.vertical),
            onSelect: { col, row in
                viewer.select(plane, col: col, row: row)
                onCursorChange?()
            },
            onScroll: {
                viewer.scroll(plane, by: $0)
                onCursorChange?()
            },
            onWindowDrag: { viewer.adjustWindow(dx: $0, dy: $1) },
            onHover: { viewer.updateHover(plane, pixel: $0) },
            onDoubleClick: {
                guard !is2D, caption == nil else { return }
                withAnimation(.snappy(duration: 0.25)) { viewer.toggleMaximized(plane) }
            },
            drawingMode: drawing,
            annotations: viewer.annotations(for: plane),
            onDrawBegan: { col, row in viewer.beginMeasurement(plane, col: col, row: row) },
            onDrawChanged: { col, row in viewer.updateMeasurement(plane, col: col, row: row) },
            onDrawEnded: { viewer.endMeasurement() }
        )
        .overlay(alignment: .topLeading) {
            if !is2D {
                HUDPill {
                    HStack(spacing: 6) {
                        Circle().fill(tint).frame(width: 7, height: 7)
                        Text(caption ?? plane.rawValue).foregroundStyle(.white).lineLimit(1)
                    }
                }
                .padding(10)
                .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topTrailing) {
            if !is2D {
                HUDPill {
                    Text("\(slice + 1) / \(g.sliceCount)")
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.85))
                }
                .padding(10)
                .opacity(isHovering ? 1 : 0)
                .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottomLeading) {
            if isHovering {
                HoverReadout(viewer: viewer)
                    .padding(10)
                    .padding(.bottom, is2D ? 0 : 22)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .overlay(alignment: .bottom) {
            if !is2D && g.sliceCount > 1 {
                SliceScrubber(index: slice, count: g.sliceCount, tint: tint) {
                    viewer.setSlice(plane, to: $0)
                    onCursorChange?()
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
                .opacity(isHovering ? 1 : 0)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(isHovering ? tint.opacity(0.45) : Color.white.opacity(0.06), lineWidth: 1)
        )
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.18)) { isHovering = hovering }
        }
    }
}

/// Fourth tile: maximum-intensity projection or the 3-D surface.
struct FourthTileView: View {
    @Bindable var viewer: ViewerModel
    @State private var isHovering = false

    var body: some View {
        Group {
            switch viewer.fourthTile {
            case .projection: projection
            case .surface: surface
            }
        }
        .overlay(alignment: .topLeading) { modeMenu.padding(10) }
        .overlay(alignment: .topTrailing) {
            Button {
                withAnimation(.snappy(duration: 0.3)) {
                    viewer.maximizedFourthTile.toggle()
                    viewer.maximizedPlane = nil
                }
            } label: {
                HUDPill {
                    Image(systemName: viewer.maximizedFourthTile ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .foregroundStyle(.white)
                }
            }
            .buttonStyle(.plain)
            .padding(10)
            .opacity(isHovering || viewer.maximizedFourthTile ? 1 : 0)
            .help(viewer.maximizedFourthTile ? "Back to four views" : "Enlarge")
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(isHovering ? Theme.accent.opacity(0.35) : Color.white.opacity(0.06), lineWidth: 1)
        )
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.18)) { isHovering = hovering }
        }
        .task(id: surfaceKey) {
            if viewer.fourthTile == .surface && !viewer.isBuildingSurface { viewer.buildSurface() }
        }
    }

    /// Rebuild the surface when the mode, the segmentation or the time point changes.
    private var surfaceKey: String {
        "\(viewer.fourthTile == .surface)-\(viewer.segmentation?.id.uuidString ?? "head")"
    }

    private var modeMenu: some View {
        Menu {
            Section("Projection") {
                ForEach(Plane.allCases) { plane in
                    Button("MIP · \(plane.rawValue)") {
                        withAnimation { viewer.fourthTile = .projection; viewer.projectionPlane = plane }
                    }
                }
            }
            Section("3D") {
                Button(viewer.segmentation == nil ? "Head Surface" : "\(viewer.segmentation!.model.title) in 3D") {
                    withAnimation { viewer.fourthTile = .surface }
                }
            }
        } label: {
            HUDPill {
                HStack(spacing: 5) {
                    Image(systemName: viewer.fourthTile == .surface ? "rotate.3d" : "cube.transparent")
                    Text(viewer.fourthTile == .surface ? "3D · \(viewer.surface?.title ?? "Surface")" : "MIP · \(viewer.projectionPlane.rawValue)")
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
                }
                .foregroundStyle(.white)
            }
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    private var projection: some View {
        let g = viewer.geometry(viewer.projectionPlane)
        return SliceView(
            image: viewer.projectionImage(),
            physicalSize: g.physicalSize,
            pixelSize: CGSize(width: g.width, height: g.height),
            crosshair: nil,
            labels: g.labels,
            smooth: viewer.smooth,
            onWindowDrag: { viewer.adjustWindow(dx: $0, dy: $1) }
        )
    }

    @ViewBuilder
    private var surface: some View {
        ZStack {
            Theme.canvas
            if let scene = viewer.surface, !viewer.isBuildingSurface {
                SceneView(scene: scene.scene, pointOfView: scene.camera, options: [.allowsCameraControl])
                    .id(ObjectIdentifier(scene))
                    .transition(.opacity)
                if scene.meshes.isEmpty {
                    Text("Nothing to show in 3D for this image.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else {
                VStack(spacing: 10) {
                    ProgressView().controlSize(.regular).tint(.white)
                    Text(viewer.segmentation == nil ? "Building head surface…" : "Building 3D structures…")
                        .font(.callout)
                        .foregroundStyle(.white.opacity(0.7))
                }
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if viewer.surface != nil && isHovering {
                HUDPill { Text("Drag to rotate · scroll to zoom").foregroundStyle(.white.opacity(0.75)) }
                    .padding(10)
                    .allowsHitTesting(false)
            }
        }
    }
}

/// Value under the pointer. A separate view so only it redraws while the mouse moves.
struct HoverReadout: View {
    let viewer: ViewerModel

    var body: some View {
        if let v = viewer.hover {
            HUDPill {
                HStack(spacing: 8) {
                    if let hit = viewer.structure(at: v) {
                        Circle()
                            .fill(Color(red: Double(hit.label.r) / 255, green: Double(hit.label.g) / 255, blue: Double(hit.label.b) / 255))
                            .frame(width: 8, height: 8)
                        Text(hit.label.name)
                            .fontWeight(.bold)
                            .foregroundStyle(.white)
                        Text(String(format: "%.1f mL", hit.volumeML))
                            .foregroundStyle(.white.opacity(0.6))
                        Text("·").foregroundStyle(.white.opacity(0.4))
                    }
                    Text(NumberFormat.value(viewer.value(at: v)))
                        .fontWeight(.bold)
                        .foregroundStyle(.white)
                    if let o = viewer.overlayValue(at: v), o != 0 {
                        Text("overlay \(NumberFormat.value(o))")
                            .foregroundStyle(Color.orange.opacity(0.9))
                    }
                    Text(viewer.volume.isTwoDimensional ? "\(v.x), \(v.y)" : "\(v.x), \(v.y), \(v.z)")
                        .foregroundStyle(.white.opacity(0.6))
                }
                .monospacedDigit()
            }
        }
    }
}

/// Thin draggable slice slider.
struct SliceScrubber: View {
    let index: Int
    let count: Int
    let tint: Color
    let onChange: (Int) -> Void

    var body: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            let fraction = count > 1 ? CGFloat(index) / CGFloat(count - 1) : 0
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.14)).frame(height: 4)
                Capsule().fill(tint.opacity(0.9)).frame(width: max(4, fraction * width), height: 4)
                Circle()
                    .fill(Color.white)
                    .frame(width: 12, height: 12)
                    .shadow(color: .black.opacity(0.4), radius: 2)
                    .offset(x: fraction * (width - 12))
            }
            .frame(width: width, height: 18)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0).onChanged { value in
                    let f = min(max(value.location.x / width, 0), 1)
                    onChange(Int((f * CGFloat(count - 1)).rounded()))
                }
            )
        }
        .frame(height: 18)
    }
}
