import AntiEntropySync
import SwiftUI

/// The demo console: replica vs server roots, a map of which subtrees differ, what the last
/// pass cost against a full re-download, and the pass log.
public struct ReplicaConsoleView: View {
    @Bindable private var model: ReplicaConsoleModel

    public init(model: ReplicaConsoleModel) {
        self.model = model
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                roots
                treeMap
                costCard
                passLog
                controls
            }
            .padding()
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Anti-entropy sync")
                .font(.title2.bold())
            Text("On-device RAG replica · \(model.shape.fanout)-way tree, depth \(model.shape.depth), "
                 + "\(ReplicaConsoleModel.count(model.shape.bucketCount)) buckets · "
                 + "synthetic corpus of \(ReplicaConsoleModel.count(model.corpus.recordCount)) chunks")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if let scenario = model.currentScenario {
                Text("Scenario: \(scenario.title)")
                    .font(.footnote.weight(.semibold))
            }
        }
    }

    private var roots: some View {
        let inSync = model.serverRoot != nil && model.serverRoot == model.replicaRoot
        return HStack(spacing: 12) {
            rootBox(title: "Server", root: model.serverRoot, count: model.serverCount)
            Image(systemName: inSync ? "equal.circle.fill" : "notequal.circle.fill")
                .font(.title)
                .foregroundStyle(inSync ? .green : .orange)
                .accessibilityLabel(inSync ? "Roots match" : "Roots differ")
            rootBox(title: "Replica", root: model.replicaRoot, count: model.replicaCount)
        }
    }

    private func rootBox(title: String, root: Digest?, count: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(root.map { "root \($0.description)" } ?? "root —")
                .font(.callout.monospaced())
            Text("\(ReplicaConsoleModel.count(count)) records").font(.caption)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }

    private var treeMap: some View {
        let differs = model.cells.filter { $0 == .differs }.count
        let repaired = model.cells.filter { $0 == .repaired }.count
        let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 16)
        return VStack(alignment: .leading, spacing: 6) {
            Text("Subtrees at level \(max(0, model.shape.depth - 1)) (\(ReplicaConsoleModel.count(model.cells.count)) nodes)")
                .font(.subheadline.weight(.semibold))
            if model.cells.isEmpty {
                Text("No tree yet").font(.caption).foregroundStyle(.secondary)
            } else {
                LazyVGrid(columns: columns, spacing: 2) {
                    ForEach(Array(model.cells.enumerated()), id: \.offset) { _, cell in
                        RoundedRectangle(cornerRadius: 2)
                            .fill(color(for: cell))
                            .aspectRatio(1, contentMode: .fit)
                    }
                }
                // Narrow enough that the cost card and the pass log fit on one iPhone screen.
                .frame(maxWidth: 240)
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(differs) subtrees differ, \(repaired) repaired by the last pass")
            }
            HStack(spacing: 12) {
                legend(.orange, "differs (\(differs))")
                legend(.blue, "repaired (\(repaired))")
                legend(.gray.opacity(0.3), "in sync")
            }
            .font(.caption2)
        }
    }

    private func color(for cell: ReplicaConsoleModel.CellState) -> Color {
        switch cell {
        case .inSync: .gray.opacity(0.25)
        case .repaired: .blue
        case .differs: .orange
        }
    }

    private func legend(_ color: Color, _ label: String) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 10, height: 10)
            Text(label)
        }
    }

    private var costCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Last pass").font(.subheadline.weight(.semibold))
            if let error = model.lastError {
                Label(ReplicaConsoleModel.describe(error), systemImage: "xmark.shield.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
            }
            if let report = model.lastReport {
                Text(ReplicaConsoleModel.describe(report)).font(.callout)
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                    metric("Node hashes", ReplicaConsoleModel.count(report.nodeHashesReceived))
                    metric("Buckets listed", "\(ReplicaConsoleModel.count(report.bucketsListed)) (\(ReplicaConsoleModel.count(report.entriesReceived)) entries)")
                    metric("Records fetched", "\(ReplicaConsoleModel.count(report.recordsFetched)) of \(ReplicaConsoleModel.count(model.serverCount))")
                    metric("Bytes this pass", ReplicaConsoleModel.formatBytes(ReplicaConsoleModel.totalBytes(report)))
                    metric("Full re-download", ReplicaConsoleModel.formatBytes(model.serverPayloadBytes))
                }
                .font(.caption.monospacedDigit())
            } else if model.lastError == nil {
                Text("No pass yet").font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }

    private func metric(_ name: String, _ value: String) -> some View {
        GridRow {
            Text(name).foregroundStyle(.secondary)
            Text(value)
        }
    }

    private var passLog: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Passes").font(.subheadline.weight(.semibold))
            if model.passes.isEmpty {
                Text("None yet").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(model.passes) { line in
                Text(line.text)
                    .font(.caption)
                    .foregroundStyle(line.failed ? .red : .primary)
            }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button("Change server") { Task { await model.changeServer() } }
                Button("Sync") { Task { await model.sync() } }
                    .buttonStyle(.borderedProminent)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    ForEach(ReplicaConsoleModel.Scenario.allCases) { scenario in
                        Button(scenario.title) { Task { await model.run(scenario) } }
                            .buttonStyle(.bordered)
                    }
                }
            }
        }
        .disabled(model.isBusy)
        .font(.callout)
    }
}
