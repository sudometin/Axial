import SwiftUI
import AppKit

/// Segments many scans in a row and collects every volume into one CSV.
@MainActor
@Observable
final class BatchModel {
    struct Item: Identifiable {
        enum Status: Equatable {
            case waiting
            case running(String)
            case done(Double) // total mL
            case failed(String)
        }
        let id = UUID()
        let url: URL
        var subject: String
        var status: Status = .waiting
        var seconds: Double?
    }

    var items: [Item] = []
    var model: SegmentationModel = .structures
    var saveLabelMaps = true
    var isRunning = false
    var isScanning = false
    var progress: Double = 0
    var summary: String?
    var outputFolder: URL?
    @ObservationIgnored private var task: Task<Void, Never>?

    // MARK: Adding

    func presentAddPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.prompt = "Add"
        panel.message = "Choose NIfTI files, or folders containing NIfTI files or DICOM series."
        if panel.runModal() == .OK { add(panel.urls) }
    }

    /// Each NIfTI file is a subject; each folder that holds DICOM files (and no NIfTI) is a subject.
    func add(_ urls: [URL]) {
        isScanning = true
        Task {
            let found = await Task.detached(priority: .userInitiated) { BatchModel.subjects(in: urls) }.value
            isScanning = false
            let known = Set(items.map(\.url))
            items += found.filter { !known.contains($0) }.map { Item(url: $0, subject: BatchModel.subjectName($0)) }
        }
    }

    nonisolated static func subjects(in urls: [URL]) -> [URL] {
        var result: [URL] = []
        for url in urls {
            if FileEnumerator.isDirectory(url) {
                let files = FileEnumerator.regularFiles(in: url)
                let nifti = files.filter { NIfTI.isNIfTIFile($0) }
                if !nifti.isEmpty {
                    result += nifti
                } else {
                    // Group DICOM files by their folder.
                    let folders = Set(files.filter { DicomParser.hasPreamble($0) }.map { $0.deletingLastPathComponent() })
                    result += folders.sorted { $0.path < $1.path }
                }
            } else {
                result.append(url)
            }
        }
        return result
    }

    nonisolated static func subjectName(_ url: URL) -> String {
        NIfTI.isNIfTIFile(url) ? NIfTI.displayName(for: url) : url.lastPathComponent
    }

    func remove(_ id: Item.ID) { items.removeAll { $0.id == id } }

    func clear() {
        guard !isRunning else { return }
        items = []
        summary = nil
        progress = 0
    }

    // MARK: Running

    func presentRunPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Run Here"
        panel.message = "Choose a folder for the results table\(saveLabelMaps ? " and label maps" : "")."
        if panel.runModal() == .OK, let folder = panel.url { run(into: folder) }
    }

    func run(into folder: URL) {
        guard !items.isEmpty, !isRunning else { return }
        isRunning = true
        summary = nil
        progress = 0
        outputFolder = folder
        for i in items.indices { items[i].status = .waiting; items[i].seconds = nil }
        let model = self.model
        let saveMaps = saveLabelMaps
        let jobs = items.map { ($0.id, $0.url, $0.subject) }

        task = Task {
            var rows: [String] = []
            let labels = model.labels
            let header = ["subject", "file", "total_ml"] + labels.map { "\"\($0.name) (mL)\"" }
            rows.append(header.joined(separator: ","))
            var done = 0, failed = 0

            for (index, job) in jobs.enumerated() {
                if Task.isCancelled { break }
                setStatus(job.0, .running("Loading…"))
                let started = Date()
                let outcome = await Task.detached(priority: .userInitiated) { () -> Result<(LabelMap, Volume), Error> in
                    Result<Volume, Error> {
                        let loaded = VolumeLoader.load([job.1])
                        guard let volume = loaded.volumes.first(where: { !$0.isTwoDimensional }) else {
                            throw NSError(domain: "Axial", code: 2, userInfo: [NSLocalizedDescriptionKey:
                                loaded.errors.first ?? "No 3-D image found."])
                        }
                        return volume
                    }.flatMap { volume in
                        Result<(LabelMap, Volume), Error> { (try Segmenter.runSync(volume, model: model) { _ in }, volume) }
                    }
                }.value

                switch outcome {
                case .success(let (seg, volume)):
                    let seconds = Date().timeIntervalSince(started)
                    var row = [csvField(job.2), csvField(job.1.lastPathComponent), String(format: "%.3f", seg.totalML)]
                    row += labels.map { String(format: "%.3f", seg.volumeML($0.index)) }
                    rows.append(row.joined(separator: ","))
                    if saveMaps {
                        let labelVolume = Volume(name: volume.name, kind: .nifti, dims: [volume.nx, volume.ny, volume.nz],
                                                 spacing: volume.spacing, affine: volume.affine,
                                                 voxels: seg.labels.map { Float($0) })
                        let safe = job.2.replacingOccurrences(of: "/", with: "-")
                        try? NIfTI.write(labelVolume, to: folder.appendingPathComponent("\(safe)_\(model.rawValue).nii.gz"))
                    }
                    setStatus(job.0, .done(seg.totalML), seconds: seconds)
                    done += 1
                case .failure(let error):
                    setStatus(job.0, .failed(error.localizedDescription))
                    failed += 1
                }
                progress = Double(index + 1) / Double(jobs.count)
            }

            let csvURL = folder.appendingPathComponent("axial-\(model.rawValue)-volumes.csv")
            do {
                try (rows.joined(separator: "\n") + "\n").write(to: csvURL, atomically: true, encoding: .utf8)
                summary = "Segmented \(done) scan\(done == 1 ? "" : "s")\(failed > 0 ? ", \(failed) failed" : ""). Results: \(csvURL.lastPathComponent)"
            } catch {
                summary = "Couldn't write the table: \(error.localizedDescription)"
            }
            isRunning = false
        }
    }

    func cancel() {
        task?.cancel()
    }

    func reveal() {
        if let outputFolder { NSWorkspace.shared.activateFileViewerSelecting([outputFolder]) }
    }

    private func setStatus(_ id: Item.ID, _ status: Item.Status, seconds: Double? = nil) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].status = status
        if let seconds { items[i].seconds = seconds }
    }

    private func csvField(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
}
