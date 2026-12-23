import Foundation

/// A pinned, read-only view of the server's corpus. Every request in one reconciliation
/// pass names the same snapshot, so the pass compares against one consistent tree even
/// while the server keeps accepting writes.
public struct SnapshotHandle: Hashable, Sendable {
    /// The server uses it to find the retained tree. It must strictly increase with every new
    /// snapshot of a corpus, across server restarts, and stays the same while the corpus does
    /// not change. That lets a `ReplicaSource` refuse a rollback: persist the highest id it has
    /// accepted from `openSnapshot` together with that snapshot's root, refuse any lower id, and
    /// accept an equal id only with the same root. (The reconciler itself does not compare ids.)
    public let id: UInt64
    /// The snapshot's root hash. The replica trusts this value (it must come over an
    /// authenticated channel from the origin) and checks every other response against it.
    public let root: Digest
    /// The tree shape the server uses. Must equal the replica's shape.
    public let shape: TreeShape
    /// Number of records in the snapshot, as the server reports it. Used only for display;
    /// nothing is decided from it.
    public let recordCount: Int

    public init(id: UInt64, root: Digest, shape: TreeShape, recordCount: Int) {
        self.id = id
        self.root = root
        self.shape = shape
        self.recordCount = recordCount
    }
}

/// Errors a `ReplicaSource` throws that the reconciler knows how to handle.
public enum ReplicaSourceError: Error, Equatable, Sendable {
    /// The server no longer retains this snapshot. The reconciler opens a new one and starts
    /// over (up to `ReconcilerConfiguration.maxRestarts` times).
    case snapshotExpired
}

/// The server side of anti-entropy, as the replica sees it. Four calls, all against a pinned
/// snapshot. None of them needs server-side state per client: no cursor, no change log, no
/// tombstones.
///
/// Implementations may answer from anywhere (origin, CDN, cache) except `openSnapshot`, whose
/// root hash is the one value the replica trusts. Every other answer is checked against it.
public protocol ReplicaSource: Sendable {
    /// Pins the server's current state and returns its handle.
    func openSnapshot() async throws -> SnapshotHandle

    /// The hash of each node in `paths`, which all lie at the same level.
    func nodeHashes(_ paths: [NodePath], in snapshot: SnapshotHandle) async throws -> [NodePath: Digest]

    /// The (key, digest) entries of each bucket in `buckets`. An empty bucket maps to `[:]`.
    func bucketEntries(_ buckets: [Int], in snapshot: SnapshotHandle) async throws -> [Int: [RecordKey: Digest]]

    /// The payload bytes of each key in `keys`.
    func payloads(for keys: [RecordKey], in snapshot: SnapshotHandle) async throws -> [RecordKey: Data]
}

/// The replica's durable storage. The Merkle tree is never persisted: it is rebuilt from
/// `loadDigests()` when a `Reconciler` opens, so a crash between a store write and a tree
/// update cannot leave the two out of step.
public protocol ReplicaStore: Sendable {
    /// The digest of every stored payload, computed from the bytes actually stored: recompute
    /// it, or write it in the same transaction as the payload. A digest stored separately from
    /// its payload would hide a lost or corrupted write from the next pass.
    func loadDigests() async throws -> [RecordKey: Digest]

    /// Applies one batch atomically: either every upsert and delete lands, or the call throws
    /// and none does. The reconciler updates its tree only after this returns.
    func apply(upserts: [RecordKey: Data], deletes: [RecordKey]) async throws
}
