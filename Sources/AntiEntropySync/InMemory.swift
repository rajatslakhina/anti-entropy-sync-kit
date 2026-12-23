import Foundation

/// A reference server-side `ReplicaSource` that keeps its corpus in memory.
///
/// It shows what the server has to do: keep a `MerkleTree` beside the data, treat every write
/// batch that changes the corpus as a new snapshot, and keep the last few snapshots so a pass that started on one can
/// finish on it. Tests and the demo use it; a production server would back the same four calls
/// with its database and persist snapshots rather than copy them.
///
/// Retention copies the corpus per snapshot (O(records) per write batch), which is fine for
/// thousands of records and is the first thing a real server would replace. Its snapshot ids
/// restart at 1 in every instance; a real server must persist the id so it keeps increasing
/// across restarts, as `SnapshotHandle.id` requires.
public actor InMemoryReplicaSource: ReplicaSource {
    private struct State: Sendable {
        var tree: MerkleTree
        var payloads: [RecordKey: Data]
    }

    public let shape: TreeShape
    /// How many snapshots are kept, newest included. At least 1.
    public let retainedSnapshots: Int
    private var generation: UInt64 = 1
    private var current: State
    private var retained: [UInt64: State]

    public init(shape: TreeShape = .standard, payloads: [RecordKey: Data] = [:], retainedSnapshots: Int = 2) {
        self.shape = shape
        self.retainedSnapshots = max(1, retainedSnapshots)
        let state = State(
            tree: MerkleTree(shape: shape, entries: payloads.mapValues { Digest.of($0) }),
            payloads: payloads
        )
        current = state
        retained = [1: state]
    }

    /// Applies one write batch: a `Data` value upserts, `nil` deletes. A batch that changes the
    /// corpus becomes one new snapshot; a batch that leaves the corpus unchanged (the same bytes again, or deleting an absent key)
    /// is not a new snapshot, so the id stays the same, as `SnapshotHandle.id` requires.
    public func write(_ changes: [RecordKey: Data?]) {
        let before = current.tree.root
        for (key, value) in changes {
            if let value {
                current.payloads[key] = value
                current.tree.upsert(key, digest: Digest.of(value))
            } else {
                current.payloads[key] = nil
                current.tree.remove(key)
            }
        }
        guard current.tree.root != before else { return }
        generation &+= 1
        retained[generation] = current
        // Drop the oldest snapshots beyond the retention limit.
        let keep = Set(retained.keys.sorted().suffix(retainedSnapshots))
        retained = retained.filter { keep.contains($0.key) }
    }

    /// The current tree (for display and tests).
    public var currentTree: MerkleTree { current.tree }
    /// The current payloads (for display and tests).
    public var currentPayloads: [RecordKey: Data] { current.payloads }

    // MARK: ReplicaSource

    public func openSnapshot() -> SnapshotHandle {
        SnapshotHandle(id: generation, root: current.tree.root, shape: shape, recordCount: current.tree.count)
    }

    public func nodeHashes(_ paths: [NodePath], in snapshot: SnapshotHandle) throws -> [NodePath: Digest] {
        let state = try pinned(snapshot)
        var answer: [NodePath: Digest] = [:]
        for path in paths {
            if let hash = state.tree.hash(at: path) { answer[path] = hash }
        }
        return answer
    }

    public func bucketEntries(_ buckets: [Int], in snapshot: SnapshotHandle) throws -> [Int: [RecordKey: Digest]] {
        let state = try pinned(snapshot)
        var answer: [Int: [RecordKey: Digest]] = [:]
        for bucket in buckets where (0..<shape.bucketCount).contains(bucket) {
            answer[bucket] = state.tree.entries(inBucket: bucket)
        }
        return answer
    }

    public func payloads(for keys: [RecordKey], in snapshot: SnapshotHandle) throws -> [RecordKey: Data] {
        let state = try pinned(snapshot)
        var answer: [RecordKey: Data] = [:]
        for key in keys {
            if let payload = state.payloads[key] { answer[key] = payload }
        }
        return answer
    }

    private func pinned(_ snapshot: SnapshotHandle) throws -> State {
        guard let state = retained[snapshot.id], state.tree.root == snapshot.root else {
            throw ReplicaSourceError.snapshotExpired
        }
        return state
    }
}

/// A `ReplicaStore` that keeps payloads in memory. Each `apply` is atomic because it runs as
/// one actor call.
public actor InMemoryReplicaStore: ReplicaStore {
    public private(set) var payloads: [RecordKey: Data]

    public init(payloads: [RecordKey: Data] = [:]) {
        self.payloads = payloads
    }

    public func loadDigests() -> [RecordKey: Digest] {
        payloads.mapValues { Digest.of($0) }
    }

    public func apply(upserts: [RecordKey: Data], deletes: [RecordKey]) {
        for key in deletes { payloads[key] = nil }
        payloads.merge(upserts) { _, new in new }
    }
}
