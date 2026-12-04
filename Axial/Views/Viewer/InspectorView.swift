import SwiftUI
import Charts
import AppKit
import UniformTypeIdentifiers

struct InspectorView: View {
    @Bindable var viewer: ViewerModel

    private var volume: Volume { viewer.volume }
    private var range: ClosedRange<Float> {
        let lo = volume.minValue, hi = max(volume.maxValue, volume.minValue + 1e-3)
        return lo...hi
    }

    var body: some View {
        Form {
            if !volume.isTwoDimensional {
                SegmentationSection(viewer: viewer)
            }
            if viewer.frameCount > 1 {
                TimeSeriesSection(viewer: viewer)
            }
            if viewer.fileOverlay != nil || viewer.isLoadingOverlay {
                FileOverlaySection(viewer: viewer)
            }
            if !viewer.measurements.isEmpty {
                MeasurementsSection(viewer: viewer)
            }
            windowSection
            displaySection
            cursorSection
            infoSection
        }
        .formStyle(.grouped)
    }

    // MARK: Sections

    private var windowSection: some View {
        Section {
            HistogramView(histogram: volume.histogram, minValue: volume.minValue, maxValue: volume.maxValue,
                          window: viewer.window, colormap: viewer.colormap)
                .frame(height: 70)
                .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 6, trailing: 8))

            FlowLayout(spacing: 6) {
                ForEach(viewer.windowPresets) { preset in
                    ChipButton(title: preset.name, isSelected: viewer.isCurrent(preset)) {
                        withAnimation(.easeOut(duration: 0.2)) { viewer.window = preset.window }
                    }
                }
            }
            .padding(.vertical, 2)

            DisclosureGroup("Fine-tune") {
                LabeledContent("Level") {
                    Text(NumberFormat.value(viewer.window.center)).monospacedDigit()
                }
                Slider(value: $viewer.window.center, in: range)
                    .labelsHidden()
                LabeledContent("Width") {
                    Text(NumberFormat.value(viewer.window.width)).monospacedDigit()
                }
                Slider(value: $viewer.window.width, in: Float(1e-3)...max((range.upperBound - range.lowerBound) * 2, 1e-2))
                    .labelsHidden()
            }
        } header: {
            Label("Window", systemImage: "circle.lefthalf.filled")
        } footer: {
            Text("Tip: option-drag or right-drag on any image. Sideways changes contrast, up and down changes brightness.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var displaySection: some View {
        Section {
            HStack(spacing: 8) {
                ForEach(Colormap.allCases) { map in
                    Button {
                        withAnimation(.easeOut(duration: 0.15)) { viewer.colormap = map }
                    } label: {
                        VStack(spacing: 4) {
                            ColormapBar(colormap: map)
                                .frame(height: 18)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 4)
                                        .strokeBorder(viewer.colormap == map ? Theme.accent : Color.clear, lineWidth: 2)
                                )
                            Text(map.rawValue)
                                .font(.caption2)
                                .foregroundStyle(viewer.colormap == map ? Color.primary : Color.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 2)
            Toggle("Crosshair", isOn: $viewer.showCrosshair)
            Toggle("Radiological convention", isOn: $viewer.radiological)
                .help("Show the patient's right on the left side of the screen")
            Toggle("Smooth interpolation", isOn: $viewer.smooth)
        } header: {
            Label("Display", systemImage: "paintpalette")
        }
    }

    private var cursorSection: some View {
        let v = viewer.hover ?? viewer.cursor
        let world = volume.world(v)
        return Section {
            LabeledContent("Voxel") {
                Text(volume.isTwoDimensional ? "\(v.x), \(v.y)" : "\(v.x), \(v.y), \(v.z)").monospacedDigit()
            }
            if !volume.isTwoDimensional {
                LabeledContent("World (mm)") {
                    Text(world.map(NumberFormat.mm).joined(separator: ", ")).monospacedDigit()
                }
            }
            LabeledContent("Value") {
                Text(NumberFormat.value(viewer.value(at: v))).monospacedDigit().fontWeight(.semibold)
            }
            if let hit = viewer.structure(at: v) {
                LabeledContent("Structure") {
                    Text(hit.label.name).fontWeight(.semibold).multilineTextAlignment(.trailing)
                }
            }
        } header: {
            Label(viewer.hover == nil ? "Cursor" : "Pointer", systemImage: "scope")
        }
    }

    private var infoSection: some View {
        Section {
            ForEach(volume.info) { item in
                LabeledContent(item.label) {
                    Text(item.isSensitive && !viewer.showSensitiveInfo ? "••••••" : item.value)
                        .multilineTextAlignment(.trailing)
                        .textSelection(.enabled)
                }
            }
            if volume.info.contains(where: \.isSensitive) {
                Toggle("Show identifying fields", isOn: $viewer.showSensitiveInfo)
            }
            ForEach(volume.notes, id: \.self) { note in
                Label(note, systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Label("Info", systemImage: "info.circle")
        }
    }
}

struct ColormapBar: View {
    let colormap: Colormap

    var body: some View {
        RoundedRectangle(cornerRadius: 4)
            .fill(LinearGradient(colors: colormap.stops.map { Color(red: $0.0 / 255, green: $0.1 / 255, blue: $0.2 / 255) },
                                 startPoint: .leading, endPoint: .trailing))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.white.opacity(0.15)))
    }
}

/// Log-scaled intensity histogram with the current window shaded.
struct HistogramView: View {
    let histogram: [Int]
    let minValue: Float
    let maxValue: Float
    let window: WindowLevel
    let colormap: Colormap

    var body: some View {
        Canvas { context, size in
            guard !histogram.isEmpty else { return }
            let span = CGFloat(max(maxValue - minValue, 1e-6))
            func x(_ v: Float) -> CGFloat { CGFloat(v - minValue) / span * size.width }

            // Window band
            let x0 = min(max(x(window.low), 0), size.width)
            let x1 = min(max(x(window.high), 0), size.width)
            let band = CGRect(x: x0, y: 0, width: max(x1 - x0, 1), height: size.height)
            context.fill(Path(roundedRect: band, cornerRadius: 2), with: .color(Theme.accent.opacity(0.16)))

            // Bars
            let peak = log1p(Double(histogram.max() ?? 1))
            let barWidth = size.width / CGFloat(histogram.count)
            var path = Path()
            for (i, count) in histogram.enumerated() where count > 0 {
                let h = CGFloat(log1p(Double(count)) / max(peak, 1)) * (size.height - 2)
                path.addRect(CGRect(x: CGFloat(i) * barWidth, y: size.height - h, width: max(barWidth - 0.5, 0.5), height: h))
            }
            context.fill(path, with: .color(.secondary.opacity(0.7)))

            // Window edges
            var edges = Path()
            edges.move(to: CGPoint(x: x0, y: 0)); edges.addLine(to: CGPoint(x: x0, y: size.height))
            edges.move(to: CGPoint(x: x1, y: 0)); edges.addLine(to: CGPoint(x: x1, y: size.height))
            context.stroke(edges, with: .color(Theme.accent), lineWidth: 1.5)
        }
        .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary.opacity(0.5)))
        .accessibilityLabel("Intensity histogram")
    }
}

// MARK: - AI segmentation

struct SegmentationSection: View {
    @Bindable var viewer: ViewerModel
    @State private var search = ""

    var body: some View {
        Section {
            if viewer.isSegmenting {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(viewer.segmentationStatus).font(.callout)
                        Text("Running on this Mac. Nothing is uploaded.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            } else if let segmentation = viewer.segmentation {
                result(segmentation)
            } else {
                ForEach(SegmentationModel.allCases) { model in
                    ModelButton(model: model) { viewer.segment(with: model) }
                }
            }
            if let error = viewer.segmentationError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        } header: {
            HStack(spacing: 5) {
                Image(systemName: "sparkles").foregroundStyle(Theme.accent)
                Text("AI Segmentation")
            }
        } footer: {
            if viewer.segmentation == nil && !viewer.isSegmenting {
                Text("BrainChop MeshNet models, run on your GPU with Metal. Research use only.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func result(_ seg: LabelMap) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(seg.model.title).font(.headline)
                Text(String(format: "%.0f mL labelled · %.1f s on GPU", seg.totalML, seg.duration))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Spacer()
            Menu {
                Button("Export Report (PDF)…") { exportReport() }
                Button("Export Labels as NIfTI…") { exportNIfTI() }
                Button("Export Volumes as CSV…") { exportCSV() }
                Divider()
                ForEach(SegmentationModel.allCases) { model in
                    Button("Run \(model.title)") { viewer.segment(with: model) }
                }
                Divider()
                Button("Clear Segmentation", role: .destructive) { viewer.clearSegmentation() }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.button)
            .buttonStyle(.borderless)
            .menuIndicator(.hidden)
            .fixedSize()
        }

        Button {
            exportReport()
        } label: {
            Label("Export Report (PDF)", systemImage: "doc.richtext")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.regular)

        Toggle("Show overlay", isOn: $viewer.showOverlay.animation())
        if viewer.showOverlay {
            LabeledContent("Opacity") {
                Slider(value: $viewer.overlayOpacity, in: 0.1...1)
                    .frame(maxWidth: 150)
            }
        }
        Toggle("Skull-stripped view", isOn: $viewer.skullStripped.animation())
            .help("Darken everything outside the segmented brain")

        let present = seg.model.labels.filter { seg.counts[Int($0.index)] > 0 }
        if present.count > 12 {
            TextField("Search \(present.count) structures", text: $search)
                .textFieldStyle(.roundedBorder)
            HStack {
                Button("Show All") { viewer.showAllLabels() }
                Button("Hide All") { viewer.hideAllLabels() }
            }
            .controlSize(.small)
        }
        ForEach(present.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }) { label in
            LabelRow(label: label, volumeML: seg.volumeML(label.index),
                     isHidden: viewer.hiddenLabels.contains(label.index),
                     toggle: { viewer.toggle(label.index) },
                     locate: { withAnimation(.snappy) { viewer.locate(label.index) } })
        }
        Text("Click a name to jump to it. Hover an image to identify structures.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private func exportReport() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = "\(safeName)-report.pdf"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try SegmentationReport.writePDF(viewer: viewer, to: url)
            NSWorkspace.shared.open(url)
        } catch {
            viewer.segmentationError = error.localizedDescription
        }
    }

    private func exportNIfTI() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(safeName)-\(viewer.segmentation?.model.rawValue.lowercased() ?? "labels").nii.gz"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try viewer.exportSegmentation(to: url) } catch { viewer.segmentationError = error.localizedDescription }
    }

    private func exportCSV() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "\(safeName)-volumes.csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try viewer.segmentationCSV().write(to: url, atomically: true, encoding: .utf8) }
        catch { viewer.segmentationError = error.localizedDescription }
    }

    private var safeName: String {
        viewer.volume.name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: " · ", with: "-")
    }
}

private struct ModelButton: View {
    let model: SegmentationModel
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: model.symbol)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 32, height: 32)
                    .background(Theme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 1) {
                    Text(model.title).font(.callout.weight(.semibold))
                    Text(model.subtitle).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "play.fill")
                    .font(.caption)
                    .foregroundStyle(isHovering ? Theme.accent : Color.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

private struct LabelRow: View {
    let label: SegmentLabel
    let volumeML: Double
    let isHidden: Bool
    let toggle: () -> Void
    let locate: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: toggle) {
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color(red: Double(label.r) / 255, green: Double(label.g) / 255, blue: Double(label.b) / 255))
                    .frame(width: 12, height: 12)
                    .opacity(isHidden ? 0.25 : 1)
                    .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(Color.primary.opacity(0.2)))
            }
            .buttonStyle(.plain)
            .help(isHidden ? "Show \(label.name)" : "Hide \(label.name)")

            Button(action: locate) {
                HStack {
                    Text(label.name)
                        .foregroundStyle(isHidden ? Color.secondary : Color.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Text(volumeML >= 10 ? String(format: "%.0f mL", volumeML) : String(format: "%.1f mL", volumeML))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Jump to \(label.name)")

            Button(action: toggle) {
                Image(systemName: isHidden ? "eye.slash" : "eye")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(width: 16)
            }
            .buttonStyle(.plain)
        }
    }
}

// MARK: - Time series

struct TimeSeriesSection: View {
    @Bindable var viewer: ViewerModel

    private struct TimePoint: Identifiable {
        let id: Int
        let t: Double
        let v: Double
    }

    var body: some View {
        let v = viewer.hover ?? viewer.cursor
        let course = viewer.timeCourse(at: v)
        let step: Double = viewer.volume.timeSeries?.repetitionTime ?? 1
        let points: [TimePoint] = course.enumerated().map { TimePoint(id: $0.offset, t: Double($0.offset) * step, v: Double($0.element)) }
        let now: Double = Double(viewer.frame) * step
        let average = computeMean(course)
        let spread = computeSD(course, mean: average)
        Section {
            Chart {
                ForEach(points) { p in
                    LineMark(x: .value("Time", p.t), y: .value("Signal", p.v))
                        .foregroundStyle(Theme.accent)
                        .interpolationMethod(.monotone)
                }
                RuleMark(x: .value("Now", now))
                    .foregroundStyle(Color.white.opacity(0.5))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
            }
            .chartXAxisLabel(viewer.volume.timeSeries?.repetitionTime == nil ? "Volume" : "Seconds")
            .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) }
            .frame(height: 120)
            .padding(.vertical, 4)

            LabeledContent("Speed") {
                Picker("Speed", selection: $viewer.playbackFPS) {
                    Text("4 fps").tag(4.0)
                    Text("8 fps").tag(8.0)
                    Text("16 fps").tag(16.0)
                    Text("30 fps").tag(30.0)
                }
                .labelsHidden()
                .fixedSize()
            }
            LabeledContent("Mean ± SD") {
                Text("\(NumberFormat.value(Float(average))) ± \(NumberFormat.value(Float(spread)))").monospacedDigit()
            }
            if average != 0 {
                LabeledContent("tSNR") { Text(String(format: "%.1f", average / max(spread, 1e-9))).monospacedDigit() }
            }
        } header: {
            Label("Time Series", systemImage: "waveform.path.ecg")
        } footer: {
            Text(viewer.hover == nil ? "Signal at the crosshair." : "Signal under the pointer.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func computeMean(_ x: [Float]) -> Double {
        guard !x.isEmpty else { return 0 }
        var total = 0.0
        for value in x { total += Double(value) }
        return total / Double(x.count)
    }

    private func computeSD(_ x: [Float], mean: Double) -> Double {
        guard x.count > 1 else { return 0 }
        var ss = 0.0
        for value in x { ss += (Double(value) - mean) * (Double(value) - mean) }
        return (ss / Double(x.count - 1)).squareRoot()
    }
}

// MARK: - File overlay

struct FileOverlaySection: View {
    @Bindable var viewer: ViewerModel

    var body: some View {
        Section {
            if viewer.isLoadingOverlay {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading and resampling…").font(.callout)
                }
            } else if let overlay = viewer.fileOverlay {
                LabeledContent(overlay.name) {
                    Text(overlay.isLabelMap ? "\(overlay.labelCount) labels" : "map ±\(NumberFormat.value(overlay.maxAbs))")
                        .foregroundStyle(.secondary)
                }
                Toggle("Show", isOn: $viewer.showFileOverlay)
                LabeledContent("Opacity") {
                    Slider(value: $viewer.fileOverlayOpacity, in: 0.1...1).frame(maxWidth: 150)
                }
                if !overlay.isLabelMap {
                    LabeledContent("Threshold") {
                        HStack {
                            Slider(value: $viewer.fileOverlayThreshold, in: 0...max(overlay.maxAbs, 1e-3))
                                .frame(maxWidth: 110)
                            Text(NumberFormat.value(viewer.fileOverlayThreshold)).monospacedDigit().frame(width: 44, alignment: .trailing)
                        }
                    }
                    HStack(spacing: 6) {
                        Text("−").foregroundStyle(.secondary)
                        LinearGradient(colors: [Color(red: 0.08, green: 1, blue: 1), Color(red: 0, green: 0.35, blue: 1),
                                                .clear, Color.red, Color.yellow],
                                       startPoint: .leading, endPoint: .trailing)
                            .frame(height: 8)
                            .clipShape(RoundedRectangle(cornerRadius: 3))
                        Text("+").foregroundStyle(.secondary)
                    }
                }
                Button("Remove Overlay", role: .destructive) { withAnimation { viewer.fileOverlay = nil } }
                    .controlSize(.small)
            }
        } header: {
            Label("Overlay", systemImage: "square.2.layers.3d")
        }
    }
}

// MARK: - Measurements

struct MeasurementsSection: View {
    @Bindable var viewer: ViewerModel

    var body: some View {
        Section {
            ForEach(viewer.measurements) { m in
                HStack(spacing: 8) {
                    Image(systemName: m.kind == .ruler ? "ruler" : "circle.dashed")
                        .foregroundStyle(Color(red: 1, green: 0.82, blue: 0.25))
                        .frame(width: 16)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title(m)).monospacedDigit()
                        Text("\(m.plane.rawValue) · slice \(m.slice + 1)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        withAnimation {
                            viewer.cursor = viewer.geometry(m.plane).moving(viewer.cursor, toSlice: m.slice)
                        }
                    } label: { Image(systemName: "scope") }
                        .buttonStyle(.borderless)
                        .help("Go to this slice")
                    Button {
                        withAnimation { viewer.deleteMeasurement(m.id) }
                    } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                        .buttonStyle(.borderless)
                        .help("Delete")
                }
            }
            Button("Copy as CSV") { copyCSV() }
                .controlSize(.small)
        } header: {
            Label("Measurements", systemImage: "ruler")
        }
    }

    private func title(_ m: SliceMeasurement) -> String {
        switch m.kind {
        case .ruler:
            return String(format: "%.1f mm", viewer.lengthMM(m))
        case .roi:
            guard let s = viewer.roiStats(m) else { return "ROI" }
            return "\(NumberFormat.value(Float(s.mean))) ± \(NumberFormat.value(Float(s.sd))) · " + String(format: "%.0f mm²", s.areaMM2)
        }
    }

    private func copyCSV() {
        var csv = "type,plane,slice,length_mm,mean,sd,min,max,area_mm2\n"
        for m in viewer.measurements {
            switch m.kind {
            case .ruler:
                csv += "ruler,\(m.plane.rawValue),\(m.slice + 1),\(String(format: "%.2f", viewer.lengthMM(m))),,,,,\n"
            case .roi:
                if let s = viewer.roiStats(m) {
                    csv += "roi,\(m.plane.rawValue),\(m.slice + 1),\(String(format: "%.2f", viewer.lengthMM(m))),\(s.mean),\(s.sd),\(s.min),\(s.max),\(String(format: "%.1f", s.areaMM2))\n"
                }
            }
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(csv, forType: .string)
    }
}
