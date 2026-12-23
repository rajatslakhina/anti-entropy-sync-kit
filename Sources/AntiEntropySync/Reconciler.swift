import Foundation

/// Limits for one reconciliation pass. Every value is clamped in `init`: no limit can be
/// negative, and the request and record limits are at least 1.
public struct ReconcilerConfiguration: Sendable, Equatable {
    /// Most node paths (or buckets) asked for in one request. At least 1.
    public let maxPathsPerRequest: Int
    /// Most payloads asked for in one request; also the size of each store batch (upserts and
    /// deletes alike). At least 1.
    public let maxRecordsPerRequest: Int
    /// Most payloads one pass downloads, across all its attempts (restarts included). A pass
    /// that would need more stops at this many and reports `.partial`; the next pass carries
    /// on. At least 1.
    public let maxRecordsPerPass: Int
    /// How many times one pass may start over because its snapshot expired. At least 0.
    public let maxRestarts: Int

    public init(
        maxPathsPerRequest: Int = 1_024,
        maxRecordsPerRequest: Int = 64,
        maxRecordsPerPass: Int = 2_000,
        maxRestarts: Int = 3
    ) {
        self.maxPathsPerRequest = max(1, maxPathsPerRequest)
        self.maxRecordsPerRequest = max(1, maxRecordsPerRequest)
        self.maxRecordsPerPass = max(1, maxRecordsPerPass)
        self.maxRestarts = max(0, maxRestarts)
    }
}

/// How a pass ended.
public enum ReconcileOutcome: Sendable, Equatable {
    /// The roots already matched and the pass changed nothing.
    case alreadyInSync
    /// The local tree's root now equals the snapshot's root. Also reported when an earlier
    /// attempt of the same pass (before a restart) applied changes and the final attempt then
    /// found the roots equal.
    case converged
    /// The pass hit `maxRecordsPerPass` (counted across its attempts). In the final attempt,
    /// every delete and the upserts that still fit the budget (in key byte order) were applied;
    /// `remainingUpserts` are left for the next pass. Deletes cost no download, so the budget
    /// does not count them. Only payload downloads are bounded: the walk and the listings of a
    /// pass still cover the whole outstanding difference.
    case partial(remainingUpserts: Int)
}

/// What one pass did and what it cost. Every count covers all attempts of the pass, restarts
/// included, and saturates at `Int.max` instead of trapping.
public struct ReconcileReport: Sendable, Equatable {
    public internal(set) var outcome: ReconcileOutcome = .alreadyInSync
    /// The snapshot the pass finished against.
    public internal(set) var snapshotID: UInt64 = 0
    /// Requests sent to the source, across restarts, including requests that failed.
    public internal(set) var roundTrips = 0
    /// Node hashes received (all levels below the root).
    public internal(set) var nodeHashesReceived = 0
    /// Buckets whose entry listings were received.
    public internal(set) var bucketsListed = 0
    /// (key, digest) entries received in bucket listings.
    public internal(set) var entriesReceived = 0
    /// Payloads downloaded and applied.
    public internal(set) var recordsFetched = 0
    /// Bytes of the payloads downloaded and applied.
    public internal(set) var payloadBytes = 0
    /// Estimated bytes of tree metadata received: 32 per node hash, key length + 32 per entry.
    /// An estimate of the information sent, not of any wire format.
    public internal(set) var metadataBytes = 0
    /// Local records deleted because the snapshot does not have them.
    public internal(set) var recordsDeleted = 0
    /// Times the pass started over because its snapshot expired.
    public internal(set) var restarts = 0

    /// An empty report (`.alreadyInSync`, every count 0).
    public init() {}

    /// A report with every field given, for example to drive UI tests of your own.
    public init(
        outcome: ReconcileOutcome,
        snapshotID: UInt64,
        roundTrips: Int,
        nodeHashesReceived: Int,
        bucketsListed: Int,
        entriesReceived: Int,
        recordsFetched: Int,
        payloadBytes: Int,
        metadataBytes: Int,
        recordsDeleted: Int,
        restarts: Int
    ) {
        self.outcome = outcome
        self.snapshotID = snapshotID
        self.roundTrips = roundTrips
        self.nodeHashesReceived = nodeHashesReceived
        self.bucketsListed = bucketsListed
        self.entriesReceived = entriesReceived
        self.recordsFetched = recordsFetched
        self.payloadBytes = payloadBytes
        self.metadataBytes = metadataBytes
        self.recordsDeleted = recordsDeleted
        self.restarts = restarts
    }
}

/// A response that breaks the protocol. The pass stops and applies nothing further.
public enum ProtocolViolation: Sendable, Equatable {
    /// A node-hash response left out a requested path or added one that was not requested.
    case nodeHashesDoNotMatchRequest(level: Int)
    /// The children's hashes do not hash to their parent's hash.
    case childrenDoNotMatchParent(NodePath)
    /// A bucket listing left out a requested bucket or added one that was not requested.
    case bucketListingDoesNotMatchRequest
    /// A bucket's entries do not hash to the bucket hash.
    case bucketDoesNotMatchHash(bucket: Int)
    /// A listed key does not belong in the bucket it was listed under.
    case keyInWrongBucket(RecordKey)
    /// A payload response left out a requested key or added one that was not requested.
    case payloadsDoNotMatchRequest
}

/// Why a pass failed.
public enum ReconcileError: Error, Sendable, Equatable {
    /// The server's tree shape is not the replica's.
    case shapeMismatch(local: TreeShape, remote: TreeShape)
    /// A response broke the protocol; nothing from it was applied.
    case protocolViolation(ProtocolViolation)
    /// A payload's SHA-256 is not the digest the verified tree lists for it. No record of that
    /// batch was applied; earlier, verified batches stay applied.
    case integrityFailure(RecordKey)
    /// The snapshot expired more than `maxRestarts` times in one pass.
    case snapshotChurn(restarts: Int)
}

/// Anti-entropy reconciliation of a local replica against a server snapshot.
///
/// One pass:
/// 1. pin a snapshot and compare roots (1 request);
/// 2. walk down one level at a time, asking only for the children of nodes that differ, and
///    check each set of children against its parent (`depth` levels, batched);
/// 3. list the differing buckets and check each listing against its bucket hash;
/// 4. delete local keys the snapshot lacks, then download, verify and apply changed payloads
///    in batches.
///
/// When the pass applies everything, the local tree equals the snapshot tree by construction:
/// every bucket that differed was replaced by a listing verified against the root.
///
/// Requests per pass: one for the snapshot, one per level while each level fits in
/// `maxPathsPerRequest`, one per `maxPathsPerRequest` differing buckets, and one per
/// `maxRecordsPerRequest` changed records. Bytes grow with the number of changes times
/// (fanout × depth node hashes of 32 bytes, plus the entries in each changed bucket), plus the
/// changed payloads.
///
/// Between passes, and after a partial, refused or restarted pass, the store can hold records
/// from two snapshots. Each store batch is atomic; the pass as a whole is not.
///
/// Concurrency: one pass at a time per reconciler, and one reconciler per store. A
/// `reconcile()` call that arrives while a pass is running waits for that pass and gets its
/// result (report or error), which reflects the snapshot that pass pinned; call again for
/// changes made after it. Cancelling a caller does not cancel the shared pass. There is no
/// timeout: a source call that never returns holds every caller, so the source must time out
/// its own requests. The tree and the store are changed only inside the running pass.
public actor Reconciler {
    private let store: any ReplicaStore
    private let source: any ReplicaSource
    private let configuration: ReconcilerConfiguration
    private var tree: MerkleTree
    private var inFlight: Task<ReconcileReport, Error>?
    /// Calls that joined a running pass instead of starting one (for tests).
    private(set) var joinedCalls = 0

    /// Opens a reconciler over `store`, building the tree from the store's digests.
    public init(
        store: any ReplicaStore,
        source: any ReplicaSource,
        shape: TreeShape = .standard,
        configuration: ReconcilerConfiguration = ReconcilerConfiguration()
    ) async throws {
        self.store = store
        self.source = source
        self.configuration = configuration
        tree = MerkleTree(shape: shape, entries: try await store.loadDigests())
    }

    /// The local tree's root.
    public var localRoot: Digest { tree.root }
    /// Number of local records.
    public var localCount: Int { tree.count }
    /// A copy of the local tree, for inspection and display.
    public var localTree: MerkleTree { tree }

    /// Runs one pass, or joins the pass already running.
    public func reconcile() async throws -> ReconcileReport {
        if let running = inFlight {
            joinedCalls += 1
            return try await running.value
        }
        // Unstructured on purpose: cancelling this caller must not cancel the shared pass.
        // The task clears `inFlight` itself, on the actor, as the pass ends, so a call that
        // arrives after that starts a new pass instead of receiving a finished one.
        let task = Task {
            defer { self.inFlight = nil }
            return try await self.runPass()
        }
        inFlight = task
        let result = await task.result
        return try result.get()
    }

    // MARK: - The pass

    private func runPass() async throws -> ReconcileReport {
        var report = ReconcileReport()
        while true {
            do {
                try await attempt(&report)
                return report
            } catch ReplicaSourceError.snapshotExpired {
                guard report.restarts < configuration.maxRestarts else {
                    throw ReconcileError.snapshotChurn(restarts: report.restarts)
                }
                // Cannot overflow: restarts < maxRestarts <= Int.max here.
                report.restarts += 1
            }
        }
    }

    private func attempt(_ report: inout ReconcileReport) async throws {
        // Counted before sending, so a request that throws (an expired snapshot) still counts.
        report.roundTrips = Saturating.add(report.roundTrips, 1)
        let snapshot = try await source.openSnapshot()
        report.snapshotID = snapshot.id
        guard snapshot.shape == tree.shape else {
            throw ReconcileError.shapeMismatch(local: tree.shape, remote: snapshot.shape)
        }
        guard snapshot.root != tree.root else {
            // Equal roots after an earlier attempt already applied changes still mean this pass
            // brought the replica in line, so it reports `.converged`.
            let changedEarlier = report.recordsFetched > 0 || report.recordsDeleted > 0
            report.outcome = changedEarlier ? .converged : .alreadyInSync
            return
        }

        let differingBuckets = try await descend(snapshot, &report)
        let listings = try await listBuckets(differingBuckets, snapshot, &report)

        // Diff each differing bucket: the snapshot's entries win.
        var upserts: [RecordKey: Digest] = [:]
        var deletes: [RecordKey] = []
        for (bucket, remote) in listings {
            let local = tree.entries(inBucket: bucket)
            for (key, digest) in remote where local[key] != digest {
                upserts[key] = digest
            }
            for key in local.keys where remote[key] == nil {
                deletes.append(key)
            }
        }

        if !deletes.isEmpty {
            deletes.sort()
            for batch in deletes.chunked(configuration.maxRecordsPerRequest) {
                try await store.apply(upserts: [:], deletes: batch)
                for key in batch { tree.remove(key) }
                report.recordsDeleted = Saturating.add(report.recordsDeleted, batch.count)
            }
        }

        let ordered = upserts.keys.sorted()
        // The budget covers the whole pass: payloads an expired attempt already fetched count.
        // `max(0, …)` never changes the value (recordsFetched never exceeds the budget), but it
        // keeps `prefix` from trapping if that invariant is ever broken.
        let allowance = max(0, configuration.maxRecordsPerPass - report.recordsFetched)
        let thisPass = Array(ordered.prefix(allowance))
        for batch in thisPass.chunked(configuration.maxRecordsPerRequest) {
            // Counted before sending, so a request that throws (an expired snapshot) still counts.
            report.roundTrips = Saturating.add(report.roundTrips, 1)
            let payloads = try await source.payloads(for: batch, in: snapshot)
            guard payloads.count == batch.count, batch.allSatisfy({ payloads[$0] != nil }) else {
                throw ReconcileError.protocolViolation(.payloadsDoNotMatchRequest)
            }
            // Verify the whole batch before applying any of it.
            for key in batch where Digest.of(payloads[key] ?? Data()) != upserts[key] {
                throw ReconcileError.integrityFailure(key)
            }
            try await store.apply(upserts: payloads, deletes: [])
            for key in batch {
                // Both lookups succeed: `upserts` holds every key in `ordered`, and every key
                // in `batch` was checked against `payloads` above.
                guard let digest = upserts[key], let payload = payloads[key] else { continue }
                tree.upsert(key, digest: digest)
                report.payloadBytes = Saturating.add(report.payloadBytes, payload.count)
            }
            report.recordsFetched = Saturating.add(report.recordsFetched, batch.count)
        }

        let remaining = ordered.count - thisPass.count
        report.outcome = remaining > 0 ? .partial(remainingUpserts: remaining) : .converged
    }

    /// Walks from the root to the buckets, keeping only nodes whose hash differs from the
    /// local one. Each set of children is checked against its (already verified) parent.
    /// Returns each differing bucket with its verified hash.
    private func descend(_ snapshot: SnapshotHandle, _ report: inout ReconcileReport) async throws -> [Int: Digest] {
        let shape = tree.shape
        var verified: [NodePath: Digest] = [.root: snapshot.root]
        var frontier: [NodePath] = [.root]
        for level in 1...shape.depth {
            let requested = frontier.flatMap { shape.children(of: $0) }
            var received: [NodePath: Digest] = [:]
            for chunk in requested.chunked(configuration.maxPathsPerRequest) {
                // Counted before sending, so a request that throws (an expired snapshot) still counts.
                report.roundTrips = Saturating.add(report.roundTrips, 1)
                let answer = try await source.nodeHashes(chunk, in: snapshot)
                guard answer.count == chunk.count, chunk.allSatisfy({ answer[$0] != nil }) else {
                    throw ReconcileError.protocolViolation(.nodeHashesDoNotMatchRequest(level: level))
                }
                // Counted per chunk, so hashes received before a later chunk throws still count.
                report.nodeHashesReceived = Saturating.add(report.nodeHashesReceived, answer.count)
                report.metadataBytes = Saturating.add(report.metadataBytes, Saturating.multiply(answer.count, Digest.byteCount))
                received.merge(answer) { _, new in new }
            }

            var next: [NodePath] = []
            for parent in frontier {
                let children = shape.children(of: parent)
                // Every child was checked present above, so no child is dropped here.
                let childHashes = children.compactMap { received[$0] }
                guard let parentHash = verified[parent],
                      MerkleTree.internalHash(of: childHashes[...]) == parentHash
                else {
                    throw ReconcileError.protocolViolation(.childrenDoNotMatchParent(parent))
                }
                for (child, hash) in zip(children, childHashes) {
                    verified[child] = hash
                    if tree.hash(at: child) != hash { next.append(child) }
                }
            }
            frontier = next
        }
        // At level `depth` a node's index is its bucket number. Every frontier node was
        // added to `verified` in the loop above.
        var buckets: [Int: Digest] = [:]
        for path in frontier {
            if let hash = verified[path] { buckets[path.index] = hash }
        }
        return buckets
    }

    /// Lists `buckets` and checks each listing against its verified bucket hash.
    private func listBuckets(
        _ buckets: [Int: Digest],
        _ snapshot: SnapshotHandle,
        _ report: inout ReconcileReport
    ) async throws -> [Int: [RecordKey: Digest]] {
        let shape = tree.shape
        var listings: [Int: [RecordKey: Digest]] = [:]
        for chunk in buckets.keys.sorted().chunked(configuration.maxPathsPerRequest) {
            // Counted before sending, so a request that throws (an expired snapshot) still counts.
            report.roundTrips = Saturating.add(report.roundTrips, 1)
            let answer = try await source.bucketEntries(chunk, in: snapshot)
            guard answer.count == chunk.count, chunk.allSatisfy({ answer[$0] != nil }) else {
                throw ReconcileError.protocolViolation(.bucketListingDoesNotMatchRequest)
            }
            // Counted per chunk as received, so listings received before a later chunk throws
            // `snapshotExpired` (and the pass restarts) still count.
            report.bucketsListed = Saturating.add(report.bucketsListed, answer.count)
            for entries in answer.values {
                report.entriesReceived = Saturating.add(report.entriesReceived, entries.count)
                for key in entries.keys {
                    report.metadataBytes = Saturating.add(report.metadataBytes, Saturating.add(key.utf8.count, Digest.byteCount))
                }
            }
            listings.merge(answer) { _, new in new }
        }
        for (bucket, entries) in listings {
            for key in entries.keys where shape.bucket(for: key) != bucket {
                throw ReconcileError.protocolViolation(.keyInWrongBucket(key))
            }
            // The listing must hash to the bucket hash `descend` verified against the root.
            guard let expected = buckets[bucket], MerkleTree.bucketHash(of: entries) == expected else {
                throw ReconcileError.protocolViolation(.bucketDoesNotMatchHash(bucket: bucket))
            }
        }
        return listings
    }

}

// MARK: - Helpers

/// Integer helpers that saturate instead of trapping on overflow.
enum Saturating {
    static func add(_ lhs: Int, _ rhs: Int) -> Int {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? (rhs > 0 ? Int.max : Int.min) : sum
    }

    static func multiply(_ lhs: Int, _ rhs: Int) -> Int {
        let (product, overflow) = lhs.multipliedReportingOverflow(by: rhs)
        guard overflow else { return product }
        return (lhs < 0) == (rhs < 0) ? Int.max : Int.min
    }
}

extension Array {
    /// Consecutive slices of at most `size` elements. `size` below 1 is treated as 1.
    func chunked(_ size: Int) -> [[Element]] {
        let step = Swift.max(1, size)
        return stride(from: 0, to: count, by: step).map { start in
            Array(self[start..<Swift.min(start + step, count)])
        }
    }
}
