import SwiftUI
import AppKit

/// One row of the volume table: a structure with left / right / total volumes.
struct ReportRow: Identifiable {
    let id = UUID()
    let name: String
    let left: Double?
    let right: Double?
    let total: Double

    /// Asymmetry index in %: 200·(L − R)/(L + R). Positive = larger on the left.
    var asymmetry: Double? {
        guard let left, let right, left + right > 0 else { return nil }
        return 200 * (left - right) / (left + right)
    }
}

enum SegmentationReport {
    private static let midlineStructures: Set<String> = [
        "3rd Ventricle", "4th Ventricle", "Brain Stem", "CSF",
        "Corpus Callosum (Posterior)", "Corpus Callosum (Mid-Posterior)", "Corpus Callosum (Central)",
        "Corpus Callosum (Mid-Anterior)", "Corpus Callosum (Anterior)",
    ]

    /// Pairs left/right labels by name. Models without hemisphere labels are split at the midline.
    static func rows(for seg: LabelMap) -> [ReportRow] {
        let labels = seg.model.labels.filter { seg.counts[Int($0.index)] > 0 }
        if seg.model == .brainMask {
            return labels.map { ReportRow(name: "Whole brain", left: seg.leftML($0.index), right: seg.rightML($0.index),
                                          total: seg.volumeML($0.index)) }
        }
        var rows: [ReportRow] = []
        var seen = Set<String>()
        for label in labels where !seen.contains(label.baseName) {
            seen.insert(label.baseName)
            if label.hemisphere == .none {
                let midline = midlineStructures.contains(label.baseName)
                rows.append(ReportRow(name: label.baseName,
                                      left: midline ? nil : seg.leftML(label.index),
                                      right: midline ? nil : seg.rightML(label.index),
                                      total: seg.volumeML(label.index)))
            } else {
                let pair = labels.filter { $0.baseName == label.baseName }
                let left = pair.first { $0.hemisphere == .left }.map { seg.volumeML($0.index) } ?? 0
                let right = pair.first { $0.hemisphere == .right }.map { seg.volumeML($0.index) } ?? 0
                rows.append(ReportRow(name: label.baseName, left: left, right: right, total: left + right))
            }
        }
        return rows
    }

    /// Renders the report as a single PDF page (A4 width, height fits the content).
    @MainActor
    static func writePDF(viewer: ViewerModel, to url: URL) throws {
        guard let seg = viewer.segmentation else { return }
        let images = Plane.allCases.compactMap { viewer.snapshot($0) }
        let view = ReportView(
            scanName: viewer.volume.name,
            seg: seg,
            rows: rows(for: seg),
            images: images
        )
        .frame(width: 595)
        .environment(\.colorScheme, .light)

        let renderer = ImageRenderer(content: view)
        var written = false
        renderer.render { size, draw in
            var box = CGRect(origin: .zero, size: size)
            guard let context = CGContext(url as CFURL, mediaBox: &box, nil) else { return }
            context.beginPDFPage(nil)
            draw(context)
            context.endPDFPage()
            context.closePDF()
            written = true
        }
        if !written { throw CocoaError(.fileWriteUnknown) }
    }
}

private struct ReportView: View {
    let scanName: String
    let seg: LabelMap
    let rows: [ReportRow]
    let images: [CGImage]

    private let ink = Color(white: 0.1)
    private let muted = Color(white: 0.45)
    private let teal = Color(red: 0.1, green: 0.6, blue: 0.62)

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Header
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Brain Segmentation Report")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(ink)
                    Text(scanName)
                        .font(.system(size: 11))
                        .foregroundStyle(muted)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 3) {
                    Text("Axial").font(.system(size: 13, weight: .bold, design: .rounded)).foregroundStyle(teal)
                    Text(Date.now.formatted(date: .abbreviated, time: .shortened))
                        .font(.system(size: 9)).foregroundStyle(muted)
                }
            }
            Rectangle().fill(teal).frame(height: 2)

            // Summary
            HStack(spacing: 10) {
                summary("Model", seg.model.title)
                summary("Labelled volume", String(format: "%.0f mL", seg.totalML))
                summary("Structures", "\(rows.count)")
                summary("Runtime", String(format: "%.1f s", seg.duration))
            }

            // Images
            if !images.isEmpty {
                HStack(spacing: 8) {
                    ForEach(Array(images.enumerated()), id: \.offset) { index, image in
                        VStack(spacing: 4) {
                            Image(decorative: image, scale: 1)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(height: 150)
                                .frame(maxWidth: .infinity)
                                .background(Color.black)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                            Text(Plane.allCases[index].rawValue)
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(muted)
                        }
                    }
                }
            }

            // Table
            VStack(spacing: 0) {
                row(name: "Structure", left: "Left (mL)", right: "Right (mL)", total: "Total (mL)", ai: "Asymmetry", header: true)
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, r in
                    row(name: r.name,
                        left: r.left.map { String(format: "%.2f", $0) } ?? "—",
                        right: r.right.map { String(format: "%.2f", $0) } ?? "—",
                        total: String(format: "%.2f", r.total),
                        ai: r.asymmetry.map { String(format: "%+.1f%%", $0) } ?? "—",
                        header: false,
                        flag: abs(r.asymmetry ?? 0) > 15)
                        .background(index.isMultiple(of: 2) ? Color(white: 0.965) : Color.white)
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color(white: 0.85)))

            // Notes
            VStack(alignment: .leading, spacing: 4) {
                Text("Asymmetry index = 200·(L − R)/(L + R). Values beyond ±15% are highlighted. "
                     + (seg.model == .parcellation
                        ? "Left and right come from the model's hemisphere labels."
                        : "Left and right are split at the midline of the labelled brain."))
                Text("Segmentation by BrainChop MeshNet (MIT), run on-device on \(seg.device). "
                     + "Volumes depend on scan quality and contrast. Structure models expect T1-weighted adult brains.")
                Text("For research and education only. Not a medical device and not for diagnosis.")
                    .fontWeight(.semibold)
            }
            .font(.system(size: 8))
            .foregroundStyle(muted)

            Text("Generated by Axial \(AppInfo.version) · github.com/\(AppInfo.githubUser)/Axial")
                .font(.system(size: 8))
                .foregroundStyle(muted)
                .frame(maxWidth: .infinity, alignment: .center)
        }
        .padding(32)
        .background(Color.white)
    }

    private func summary(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title.uppercased()).font(.system(size: 7, weight: .semibold)).foregroundStyle(muted)
            Text(value).font(.system(size: 12, weight: .semibold)).foregroundStyle(ink).lineLimit(1)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(white: 0.96), in: RoundedRectangle(cornerRadius: 6))
    }

    private func row(name: String, left: String, right: String, total: String, ai: String,
                     header: Bool, flag: Bool = false) -> some View {
        HStack(spacing: 6) {
            Text(name).frame(maxWidth: .infinity, alignment: .leading).lineLimit(1)
            Text(left).frame(width: 62, alignment: .trailing)
            Text(right).frame(width: 62, alignment: .trailing)
            Text(total).frame(width: 62, alignment: .trailing)
            Text(ai).frame(width: 62, alignment: .trailing)
                .foregroundStyle(flag ? Color.orange : (header ? muted : ink))
        }
        .font(.system(size: header ? 8 : 9, weight: header ? .semibold : .regular).monospacedDigit())
        .foregroundStyle(header ? muted : ink)
        .padding(.horizontal, 8)
        .padding(.vertical, header ? 6 : 3.5)
    }
}
