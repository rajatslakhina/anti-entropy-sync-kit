import AntiEntropySync
import Foundation
import Observation

/// Drives the demo console: a server holding the sample corpus, an on-device replica, and the
/// scenarios that show each part of a reconciliation pass.
@MainActor
@Observable
public final class ReplicaConsoleModel {
    /// The scenarios the demo can run from a launch argument or a button.
    public enum Scenario: String, CaseIterable, Sendable, Identifiable {
        /// Empty replica downloads the whole corpus.
        case firstSync
        /// The server re-embeds one article with a new model, deletes 2 chunks and adds 3;
        /// the replica fetches only those.
        case reembed
        /// Same change, but a bad cache flips a byte in the first payload: the batch is refused.
        case tamper
        /// Same change, but the server takes another write mid-pass: the pass starts over.
        case churn
        /// Same change with a budget of 5 records per pass: two budget passes leave 3 records,
        /// and a Sync (the normal budget) finishes.
        case budget

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .firstSync: "First sync"
            case .reembed: "Re-embed"
            case .tamper: "Tampered payload"
            case .churn: "Snapshot expires"
            case .budget: "Budget 5/pass"
            }
        }
    }

    /// How one level-(depth − 1) node compares between server and replica.
    public enum CellState: Sendable, Equatable {
        case inSync
        /// Differed when the server last changed (scenario start, a server write or Change
        /// server) and matches now. Not necessarily repaired by the last pass alone.
        case repaired
        /// Differs now.
        case differs
    }

    /// One finished pass, for the log.
    public struct PassLine: Identifiable, Sendable, Equatable {
        public let id: Int
        public let text: String
        public let failed: Bool
    }

    public let corpus: SampleCorpus
    public let shape: TreeShape
    public let configuration: ReconcilerConfiguration

    public private(set) var cells: [CellState] = []
    public private(set) var lastReport: ReconcileReport?
    public private(set) var lastError: ReconcileError?
    public private(set) var passes: [PassLine] = []
    public private(set) var serverRoot: Digest?
    public private(set) var replicaRoot: Digest?
    public private(set) var serverCount = 0
    public private(set) var replicaCount = 0
    /// Total payload bytes on the server: what a full re-download would cost.
    public private(set) var serverPayloadBytes = 0
    public private(set) var isBusy = false
    public private(set) var currentScenario: Scenario?

    private var server: InMemoryReplicaSource
    private var source: FaultInjectingSource
    private var store: InMemoryReplicaStore
    private var differedBeforePass: Set<Int> = []
    private var serverRevision = 1

    public init(
        corpus: SampleCorpus = SampleCorpus(),
        shape: TreeShape = .standard,
        configuration: ReconcilerConfiguration = ReconcilerConfiguration(maxRecordsPerPass: 10_000)
    ) {
        self.corpus = corpus
        self.shape = shape
        self.configuration = configuration
        // Retain one snapshot only, so a write during a pass really expires the pinned one.
        let server = InMemoryReplicaSource(shape: shape, payloads: corpus.payloads(), retainedSnapshots: 1)
        self.server = server
        source = FaultInjectingSource(server: server)
        store = InMemoryReplicaStore()
    }

    /// The change every non-first scenario applies: article 42 re-embedded with `embed-v2`
    /// (all its chunks change), chunks 3 and 4 of article 7 deleted, 3 new chunks for article 7.
    public func serverChange(revision: Int = 1) -> [RecordKey: Data?] {
        var changes: [RecordKey: Data?] = [:]
        for chunk in 0..<corpus.chunksPerArticle {
            changes[SampleCorpus.key(article: 42, chunk: chunk)] =
                corpus.payload(article: 42, chunk: chunk, model: "embed-v2", revision: revision)
        }
        changes[SampleCorpus.key(article: 7, chunk: 3)] = .some(nil)
        changes[SampleCorpus.key(article: 7, chunk: 4)] = .some(nil)
        for extra in 0..<3 {
            let chunk = corpus.chunksPerArticle + extra
            changes[SampleCorpus.key(article: 7, chunk: chunk)] =
                corpus.payload(article: 7, chunk: chunk, model: "embed-v1", revision: revision)
        }
        return changes
    }

    /// Resets both sides, then runs `scenario` to the end.
    public func run(_ scenario: Scenario) async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        currentScenario = scenario
        server = InMemoryReplicaSource(shape: shape, payloads: corpus.payloads(), retainedSnapshots: 1)
        source = FaultInjectingSource(server: server)
        store = InMemoryReplicaStore()
        passes = []
        lastReport = nil
        lastError = nil
        serverRevision = 1
        await refresh(markingDifferences: true)

        await performSync(budget: nil)
        guard scenario != .firstSync else { return }

        await server.write(serverChange())
        await refresh(markingDifferences: true)
        switch scenario {
        case .firstSync, .reembed:
            await performSync(budget: nil)
        case .tamper:
            await source.arm(.tamperNextPayload)
            await performSync(budget: nil)
        case .churn:
            await source.arm(.writeDuringNextDescent([SampleCorpus.key(article: 99, chunk: 0):
                corpus.payload(article: 99, chunk: 0, model: "embed-v2", revision: 1)]))
            await performSync(budget: nil)
        case .budget:
            await performSync(budget: 5)
            await performSync(budget: 5)
        }
    }

    /// Changes the server (one more revision of the scenario change) without syncing.
    public func changeServer() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        // Each tap writes a new revision, so a second tap without a Sync still changes data.
        serverRevision += 1
        await server.write(serverChange(revision: serverRevision))
        await refresh(markingDifferences: true)
    }

    /// Runs one pass with the model's configuration, or with `budget` records per pass.
    public func sync(budget: Int? = nil) async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        await performSync(budget: budget)
    }

    private func performSync(budget: Int?) async {
        let configuration = budget.map {
            ReconcilerConfiguration(
                maxPathsPerRequest: self.configuration.maxPathsPerRequest,
                maxRecordsPerRequest: self.configuration.maxRecordsPerRequest,
                maxRecordsPerPass: $0,
                maxRestarts: self.configuration.maxRestarts
            )
        } ?? self.configuration
        let number = passes.count + 1
        do {
            let reconciler = try await Reconciler(store: store, source: source, shape: shape, configuration: configuration)
            let report = try await reconciler.reconcile()
            lastReport = report
            lastError = nil
            passes.append(PassLine(id: number, text: "Pass \(number): \(Self.describe(report))", failed: false))
        } catch let error as ReconcileError {
            // Show only this pass: a refused pass has no report of its own.
            lastReport = nil
            lastError = error
            passes.append(PassLine(id: number, text: "Pass \(number): refused, \(Self.describe(error))", failed: true))
        } catch {
            lastReport = nil
            lastError = nil
            passes.append(PassLine(id: number, text: "Pass \(number): failed, \(error)", failed: true))
        }
        await refresh(markingDifferences: false)
    }

    private func refresh(markingDifferences: Bool) async {
        let serverTree = await server.currentTree
        let payloads = await server.currentPayloads
        let local = MerkleTree(shape: shape, entries: await store.loadDigests())
        serverRoot = serverTree.root
        replicaRoot = local.root
        serverCount = serverTree.count
        replicaCount = local.count
        serverPayloadBytes = payloads.values.reduce(0) { total, data in
            let (sum, overflow) = total.addingReportingOverflow(data.count)
            return overflow ? Int.max : sum
        }
        // A TreeShape's depth is at least 1, so this level is never negative.
        let level = shape.depth - 1
        let width = shape.nodeCount(atLevel: level)
        var differing: Set<Int> = []
        for index in 0..<width {
            let path = NodePath(level: level, index: index)
            if serverTree.hash(at: path) != local.hash(at: path) { differing.insert(index) }
        }
        if markingDifferences { differedBeforePass = differing }
        cells = (0..<width).map { index in
            if differing.contains(index) { return .differs }
            return differedBeforePass.contains(index) ? .repaired : .inSync
        }
    }

    // MARK: Text

    public static func describe(_ report: ReconcileReport) -> String {
        let outcome: String
        switch report.outcome {
        case .alreadyInSync: outcome = "already in sync"
        case .converged: outcome = "converged"
        case .partial(let remaining): outcome = "partial, \(count(remaining)) left"
        }
        var parts = [outcome, "\(count(report.roundTrips)) requests", "\(count(report.recordsFetched)) fetched"]
        if report.recordsDeleted > 0 { parts.append("\(count(report.recordsDeleted)) deleted") }
        if report.restarts > 0 { parts.append("\(report.restarts) restart\(report.restarts == 1 ? "" : "s")") }
        return parts.joined(separator: " · ")
    }

    public static func describe(_ error: ReconcileError) -> String {
        switch error {
        case .shapeMismatch: "tree shapes differ"
        case .protocolViolation(let violation): "protocol violation (\(violation))"
        case .integrityFailure(let key): "payload for \(key) does not match its digest"
        case .snapshotChurn(let restarts): "snapshot kept expiring (\(restarts) restarts)"
        }
    }

    /// A count with thousands separators ("4,000"), the same on every device.
    public static func count(_ value: Int) -> String {
        value.formatted(.number.locale(Locale(identifier: "en_US")))
    }

    /// Payload plus metadata bytes of a pass, saturating.
    public static func totalBytes(_ report: ReconcileReport) -> Int {
        let (sum, overflow) = report.payloadBytes.addingReportingOverflow(report.metadataBytes)
        return overflow ? Int.max : sum
    }

    /// Bytes as "2.4 MB" / "12.3 KB" / "512 B".
    public static func formatBytes(_ bytes: Int) -> String {
        // 999,950 bytes and up would round to "1000.0 KB", so they are shown in MB.
        if bytes >= 999_950 { return String(format: "%.1f MB", Double(bytes) / 1_000_000) }
        if bytes >= 1_000 { return String(format: "%.1f KB", Double(bytes) / 1_000) }
        return "\(bytes) B"
    }
}
