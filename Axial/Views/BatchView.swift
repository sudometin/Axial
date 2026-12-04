import SwiftUI

struct BatchView: View {
    @Bindable var model: BatchModel

    var body: some View {
        Group {
            if model.items.isEmpty {
                dropZone
            } else {
                VStack(spacing: 0) {
                    settings
                    Divider()
                    table
                }
            }
        }
        .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Batch Segmentation")
        .navigationSubtitle(model.items.isEmpty ? "Many scans → one table" : "\(model.items.count) scan\(model.items.count == 1 ? "" : "s")")
        .toolbar {
            ToolbarItemGroup {
                Button { model.presentAddPanel() } label: { Label("Add Scans", systemImage: "plus") }
                    .disabled(model.isRunning)
                Button { model.clear() } label: { Label("Clear", systemImage: "trash") }
                    .disabled(model.items.isEmpty || model.isRunning)
                if model.isRunning {
                    Button { model.cancel() } label: { Label("Stop", systemImage: "stop.fill") }
                } else {
                    Button { model.presentRunPanel() } label: { Label("Run", systemImage: "play.fill") }
                        .disabled(model.items.isEmpty)
                        .help("Segment every scan and write one CSV")
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if model.isRunning || model.summary != nil { statusBar }
        }
    }

    private var settings: some View {
        HStack(spacing: 14) {
            Picker("Model", selection: $model.model) {
                ForEach(SegmentationModel.allCases) { m in
                    Label(m.title, systemImage: m.symbol).tag(m)
                }
            }
            .fixedSize()
            Toggle("Save label maps (.nii.gz)", isOn: $model.saveLabelMaps)
            Spacer()
            Text(model.model.subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .disabled(model.isRunning)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var table: some View {
        Table(model.items) {
            TableColumn("") { item in statusIcon(item.status) }
                .width(20)
            TableColumn("Subject") { item in Text(item.subject).lineLimit(1) }
            TableColumn("File") { item in
                Text(item.url.lastPathComponent).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            TableColumn("Result") { item in statusText(item) }
            TableColumn("Time") { item in
                Text(item.seconds.map { String(format: "%.1f s", $0) } ?? "")
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            .width(min: 50, ideal: 60, max: 80)
        }
        .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity)
    }

    @ViewBuilder
    private func statusIcon(_ status: BatchModel.Item.Status) -> some View {
        switch status {
        case .waiting: Image(systemName: "circle").foregroundStyle(.tertiary)
        case .running: ProgressView().controlSize(.mini)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        }
    }

    @ViewBuilder
    private func statusText(_ item: BatchModel.Item) -> some View {
        switch item.status {
        case .waiting: Text("Waiting").foregroundStyle(.secondary)
        case .running(let s): Text(s).foregroundStyle(.secondary)
        case .done(let ml): Text(String(format: "%.0f mL labelled", ml)).monospacedDigit()
        case .failed(let message): Text(message).foregroundStyle(.red).lineLimit(1).help(message)
        }
    }

    private var statusBar: some View {
        HStack(spacing: 12) {
            if model.isRunning {
                ProgressView(value: model.progress).frame(maxWidth: 260)
                Text("Segmenting… \(Int(model.progress * 100))%")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            } else if let summary = model.summary {
                Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
                Text(summary).lineLimit(2)
                Spacer()
                Button("Show in Finder") { model.reveal() }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private var dropZone: some View {
        VStack(spacing: 18) {
            Image(systemName: "tablecells")
                .font(.system(size: 52, weight: .light))
                .foregroundStyle(Theme.accent)
            Text("Batch Segmentation")
                .font(.title.bold())
            Text("Drop a folder of scans. Axial segments each one on the GPU and writes a single CSV with every structure's volume, one row per subject. That's ready for your stats.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 480)
            if model.isScanning {
                ProgressView("Finding scans…").controlSize(.small)
            } else {
                Button("Choose Scans…") { model.presentAddPanel() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
            }
            Label("Each NIfTI file is one subject; each folder of DICOM files is one subject.", systemImage: "info.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 20)
                .strokeBorder(Color.secondary.opacity(0.3), style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                .padding(24)
        )
    }
}
