import Foundation

/// On-device segmentation models: BrainChop MeshNet weights (MIT licence), run on the GPU with MPSGraph.
enum SegmentationModel: String, CaseIterable, Identifiable {
    case brainMask = "mindgrab"
    case structures = "mindmap"
    case parcellation = "mindsnap"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .brainMask: "Extract Brain"
        case .structures: "Segment Structures"
        case .parcellation: "Cortical Parcellation"
        }
    }

    var subtitle: String {
        switch self {
        case .brainMask: "Skull stripping · any MRI contrast or CT"
        case .structures: "17 tissues and deep structures · T1"
        case .parcellation: "103 Desikan–Killiany regions · T1"
        }
    }

    var symbol: String {
        switch self {
        case .brainMask: "brain"
        case .structures: "square.stack.3d.up.fill"
        case .parcellation: "circle.hexagongrid.fill"
        }
    }

    // MARK: Network description (mirrors BrainChop's generated model_def.h)

    struct Spec {
        let channels: Int
        let classes: Int
        let dilations: [Int]
        let hasAffine: Bool
        /// Weight taps stored in (dx, dy, dz) order and must be swapped to (dz, dy, dx).
        let transposeTaps: Bool
    }

    var spec: Spec {
        let wide = [1, 3, 5, 7, 13, 19, 31, 19, 13, 7, 5, 3, 1]
        switch self {
        case .brainMask:
            let block: [Int] = [16, 8, 4, 2, 1]
            let dilations: [Int] = block + block + block + block + block
            return Spec(channels: 15, classes: 2, dilations: dilations, hasAffine: false, transposeTaps: false)
        case .structures:
            return Spec(channels: 24, classes: 18, dilations: wide, hasAffine: true, transposeTaps: true)
        case .parcellation:
            return Spec(channels: 24, classes: 104, dilations: wide, hasAffine: true, transposeTaps: true)
        }
    }

    enum Quantile { case linear, rank }

    struct Normalization {
        let low: Double
        let high: Double
        let epsilon: Float
        let clamp: Bool
        let mode: Quantile
    }

    var normalization: Normalization {
        switch self {
        case .brainMask: Normalization(low: 0.02, high: 0.98, epsilon: 0.001, clamp: true, mode: .linear)
        case .structures, .parcellation: Normalization(low: 0.05, high: 0.95, epsilon: 0, clamp: false, mode: .rank)
        }
    }

    // MARK: Labels

    /// Labels 1…(classes − 1) with display names, colours and hemisphere.
    var labels: [SegmentLabel] { LabelCatalog.shared.labels(for: self) }
}

enum Hemisphere: String {
    case left = "Left"
    case right = "Right"
    case none = ""
}

struct SegmentLabel: Identifiable, Hashable {
    var id: UInt8 { index }
    let index: UInt8
    /// Full display name, e.g. "Left Hippocampus".
    let name: String
    /// Name without hemisphere, used to pair left and right, e.g. "Hippocampus".
    let baseName: String
    let hemisphere: Hemisphere
    let r: UInt8
    let g: UInt8
    let b: UInt8
}

/// Reads BrainChop's colormap/label files (Weights/labels.json) and makes the names readable.
final class LabelCatalog {
    static let shared = LabelCatalog()

    private var cache: [SegmentationModel: [SegmentLabel]] = [:]
    private let lock = NSLock()

    private struct Colormap: Decodable {
        let R: [Int]
        let G: [Int]
        let B: [Int]
        let labels: [String]
    }

    func labels(for model: SegmentationModel) -> [SegmentLabel] {
        lock.lock(); defer { lock.unlock() }
        if let cached = cache[model] { return cached }
        var result: [SegmentLabel] = []
        if let url = Bundle.main.url(forResource: "labels", withExtension: "json"),
           let data = try? Data(contentsOf: url),
           let maps = try? JSONDecoder().decode([String: Colormap].self, from: data),
           let map = maps[model.rawValue] {
            for i in 1..<map.labels.count {
                let (name, base, hemi) = LabelCatalog.prettify(map.labels[i], model: model)
                result.append(SegmentLabel(
                    index: UInt8(i), name: name, baseName: base, hemisphere: hemi,
                    r: UInt8(clamping: map.R[i]), g: UInt8(clamping: map.G[i]), b: UInt8(clamping: map.B[i])
                ))
            }
        }
        if model == .brainMask {
            // A friendlier colour than BrainChop's white mask.
            result = [SegmentLabel(index: 1, name: "Brain", baseName: "Brain", hemisphere: .none, r: 64, g: 214, b: 214)]
        }
        cache[model] = result
        return result
    }

    private static let corticalNames: [String: String] = [
        "bankssts": "Banks of the Superior Temporal Sulcus",
        "caudalanteriorcingulate": "Caudal Anterior Cingulate",
        "caudalmiddlefrontal": "Caudal Middle Frontal",
        "cuneus": "Cuneus",
        "entorhinal": "Entorhinal",
        "fusiform": "Fusiform",
        "inferiorparietal": "Inferior Parietal",
        "inferiortemporal": "Inferior Temporal",
        "isthmuscingulate": "Isthmus Cingulate",
        "lateraloccipital": "Lateral Occipital",
        "lateralorbitofrontal": "Lateral Orbitofrontal",
        "lingual": "Lingual",
        "medialorbitofrontal": "Medial Orbitofrontal",
        "middletemporal": "Middle Temporal",
        "parahippocampal": "Parahippocampal",
        "paracentral": "Paracentral",
        "parsopercularis": "Pars Opercularis",
        "parsorbitalis": "Pars Orbitalis",
        "parstriangularis": "Pars Triangularis",
        "pericalcarine": "Pericalcarine",
        "postcentral": "Postcentral",
        "posteriorcingulate": "Posterior Cingulate",
        "precentral": "Precentral",
        "precuneus": "Precuneus",
        "rostralanteriorcingulate": "Rostral Anterior Cingulate",
        "rostralmiddlefrontal": "Rostral Middle Frontal",
        "superiorfrontal": "Superior Frontal",
        "superiorparietal": "Superior Parietal",
        "superiortemporal": "Superior Temporal",
        "supramarginal": "Supramarginal",
        "frontalpole": "Frontal Pole",
        "temporalpole": "Temporal Pole",
        "transversetemporal": "Transverse Temporal",
        "insula": "Insula",
    ]

    private static let specialNames: [String: String] = [
        "Inf-Lat-Vent": "Inferior Lateral Ventricle",
        "VentralDC": "Ventral DC",
        "CSF": "CSF",
        "CC_Posterior": "Corpus Callosum (Posterior)",
        "CC_Mid_Posterior": "Corpus Callosum (Mid-Posterior)",
        "CC_Central": "Corpus Callosum (Central)",
        "CC_Mid_Anterior": "Corpus Callosum (Mid-Anterior)",
        "CC_Anterior": "Corpus Callosum (Anterior)",
        "Accumbens-area": "Accumbens",
        "Inferior-Lateral-Ventricle": "Inferior Lateral Ventricle",
    ]

    static func prettify(_ raw: String, model: SegmentationModel) -> (String, String, Hemisphere) {
        var hemi = Hemisphere.none
        var base = raw
        if raw.hasPrefix("ctx-lh-") || raw.hasPrefix("ctx-rh-") {
            hemi = raw.hasPrefix("ctx-lh-") ? .left : .right
            let key = String(raw.dropFirst(7))
            base = (corticalNames[key] ?? key.capitalized) + " Cortex"
        } else {
            if raw.hasPrefix("Left-") { hemi = .left; base = String(raw.dropFirst(5)) }
            if raw.hasPrefix("Right-") { hemi = .right; base = String(raw.dropFirst(6)) }
            base = base.replacingOccurrences(of: "*", with: "").replacingOccurrences(of: "-Proper", with: "")
            base = specialNames[base] ?? base.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
        }
        let name = hemi == .none ? base : "\(hemi.rawValue) \(base)"
        return (name, base, hemi)
    }
}

/// A label volume on the same voxel grid as the image it was computed from.
struct LabelMap {
    let id = UUID()
    let model: SegmentationModel
    let labels: [UInt8]
    let counts: [Int]          // voxels per label index
    /// Voxels per label on the patient's left / right of the brain's midline (by world x).
    let leftCounts: [Int]
    let rightCounts: [Int]
    /// Centroid voxel per label (for jumping the crosshair to a structure).
    let centroids: [Voxel?]
    let voxelVolumeML: Double
    let duration: TimeInterval
    let device: String

    func volumeML(_ label: UInt8) -> Double { Double(counts[Int(label)]) * voxelVolumeML }
    func leftML(_ label: UInt8) -> Double { Double(leftCounts[Int(label)]) * voxelVolumeML }
    func rightML(_ label: UInt8) -> Double { Double(rightCounts[Int(label)]) * voxelVolumeML }

    /// Total of all non-background labels.
    var totalML: Double {
        var n = 0
        for i in 1..<counts.count { n += counts[i] }
        return Double(n) * voxelVolumeML
    }

    func label(at index: UInt8) -> SegmentLabel? {
        model.labels.first { $0.index == index }
    }

    /// Builds statistics from a label volume on `volume`'s grid.
    static func make(model: SegmentationModel, labels: [UInt8], volume: Volume,
                     duration: TimeInterval, device: String) -> LabelMap {
        let nx = volume.nx, ny = volume.ny, nz = volume.nz
        var counts = [Int](repeating: 0, count: 256)
        var sum = [(Double, Double, Double)](repeating: (0, 0, 0), count: 256)
        for z in 0..<nz {
            for y in 0..<ny {
                let row = nx * (y + ny * z)
                for x in 0..<nx {
                    let l = Int(labels[row + x])
                    guard l != 0 else { continue }
                    counts[l] += 1
                    sum[l].0 += Double(x); sum[l].1 += Double(y); sum[l].2 += Double(z)
                }
            }
        }
        // Midline: x of the centroid of all labelled voxels. In the canonical RAS volume,
        // voxel x increases towards the patient's right.
        var total = 0
        for i in 1..<256 { total += counts[i] }
        var sumX: Double = 0
        for i in 1..<256 { sumX += sum[i].0 }
        let midX: Double = total > 0 ? sumX / Double(total) : Double(nx) / 2
        var left = [Int](repeating: 0, count: 256)
        var right = [Int](repeating: 0, count: 256)
        for z in 0..<nz {
            for y in 0..<ny {
                let row = nx * (y + ny * z)
                for x in 0..<nx {
                    let l = Int(labels[row + x])
                    guard l != 0 else { continue }
                    if Double(x) < midX { left[l] += 1 } else { right[l] += 1 }
                }
            }
        }
        var centroids = [Voxel?](repeating: nil, count: 256)
        for i in 1..<256 where counts[i] > 0 {
            let n = Double(counts[i])
            let cx = Int(sum[i].0 / n)
            let cy = Int(sum[i].1 / n)
            let cz = Int(sum[i].2 / n)
            centroids[i] = Voxel(x: cx, y: cy, z: cz)
        }
        return LabelMap(model: model, labels: labels, counts: counts, leftCounts: left, rightCounts: right,
                        centroids: centroids, voxelVolumeML: volume.spacing.reduce(1, *) / 1000,
                        duration: duration, device: device)
    }
}
