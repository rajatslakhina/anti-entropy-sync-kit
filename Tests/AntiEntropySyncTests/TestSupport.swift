@testable import AntiEntropySync
import Foundation
import XCTest

func data(_ string: String) -> Data { Data(string.utf8) }

/// `count` records keyed "doc-<i>" with distinct bodies.
func sampleRecords(_ count: Int, body: String = "body") -> [RecordKey: Data] {
    var records: [RecordKey: Data] = [:]
    for index in 0..<count {
        records[RecordKey("doc-\(index)")] = data("\(body) \(index)")
    }
    return records
}

/// Nodes at `level` whose hashes differ between two trees of the same shape, counted by
/// comparing every node (independently of the reconciler's walk).
func differingNodes(_ lhs: MerkleTree, _ rhs: MerkleTree, level: Int) -> Int {
    (0..<lhs.shape.nodeCount(atLevel: level)).filter { index in
        let path = NodePath(level: level, index: index)
        return lhs.hash(at: path) != rhs.hash(at: path)
    }.count
}

/// A one-shot flag shared by racing tasks.
final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}

/// Runs `body`, giving up after `seconds`. Returns whether `body` finished in time. Two
/// unstructured tasks race for one continuation, so a body that never returns cannot hang
/// the test.
func finishes(within seconds: Double, _ body: @escaping @Sendable () async -> Void) async -> Bool {
    await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
        let once = OnceFlag()
        Task {
            await body()
            if once.claim() { continuation.resume(returning: true) }
        }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if once.claim() { continuation.resume(returning: false) }
        }
    }
}

func startReconcile(_ reconciler: Reconciler) -> Task<ReconcileReport, Error> {
    Task { try await reconciler.reconcile() }
}

/// Forwards to an `InMemoryReplicaSource` and lets a test rewrite or fail any answer.
actor ScriptedSource: ReplicaSource {
    typealias NodeRewrite = @Sendable (_ level: Int, _ answer: [NodePath: Digest]) -> [NodePath: Digest]
    typealias BucketRewrite = @Sendable ([Int: [RecordKey: Digest]]) -> [Int: [RecordKey: Digest]]
    typealias PayloadRewrite = @Sendable (_ batch: Int, _ answer: [RecordKey: Data]) -> [RecordKey: Data]

    let server: InMemoryReplicaSource
    private var expiriesLeft = 0
    private var payloadExpiriesLeft = 0
    private var payloadExpiryAfterCalls = 1
    private var beforePayloadExpiry: (@Sendable () async -> Void)?
    private var alwaysExpire = false
    private var nodeRewrite: NodeRewrite?
    private var bucketRewrite: BucketRewrite?
    private var payloadRewrite: PayloadRewrite?
    private var reportedShape: TreeShape?

    private(set) var openCalls = 0
    private(set) var nodeHashCalls = 0
    private(set) var bucketCalls = 0
    private(set) var payloadCalls = 0

    private var gateClosed = false
    private var gateWaiters: [CheckedContinuation<Void, Never>] = []
    private var openWaiters: [CheckedContinuation<Void, Never>] = []

    init(server: InMemoryReplicaSource) {
        self.server = server
    }

    func expireNodeHashes(times: Int, afterCalls: Int = 0) {
        expiriesLeft = times
        nodeExpiryAfterCalls = afterCalls
    }
    private var nodeExpiryAfterCalls = 0
    /// Hashes and listing entries this source has returned, for checking the report's counts.
    private(set) var hashesReturned = 0
    private(set) var bucketsReturned = 0
    private(set) var entriesReturned = 0
    /// The reconciler's metadata estimate for what this source returned: 32 bytes per hash,
    /// key length + 32 per listed entry.
    private(set) var metadataBytesReturned = 0
    /// `hashesReturned` at the moment the first expiry was thrown.
    private(set) var hashesReturnedAtExpiry: Int?
    private var bucketExpiriesLeft = 0
    private var bucketExpiryAfterCalls = 0

    func expireBucketEntries(times: Int, afterCalls: Int) {
        bucketExpiriesLeft = times
        bucketExpiryAfterCalls = afterCalls
    }
    /// Expires `times` payload requests, starting with the one after the first `afterCalls`.
    func expirePayloads(times: Int, afterCalls: Int = 1, before hook: (@Sendable () async -> Void)? = nil) {
        payloadExpiriesLeft = times
        payloadExpiryAfterCalls = afterCalls
        beforePayloadExpiry = hook
    }
    func expireForever() { alwaysExpire = true }
    func rewriteNodes(_ rewrite: @escaping NodeRewrite) { nodeRewrite = rewrite }
    func rewriteBuckets(_ rewrite: @escaping BucketRewrite) { bucketRewrite = rewrite }
    func rewritePayloads(_ rewrite: @escaping PayloadRewrite) { payloadRewrite = rewrite }
    func reportShape(_ shape: TreeShape) { reportedShape = shape }

    func closeGate() { gateClosed = true }
    func openGate() {
        gateClosed = false
        let waiters = gateWaiters
        gateWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    /// Returns once `openSnapshot` has been called at least once, whether that happened before
    /// or after this call.
    func waitUntilOpened() async {
        if openCalls > 0 { return }
        await withCheckedContinuation { openWaiters.append($0) }
    }

    func openSnapshot() async throws -> SnapshotHandle {
        openCalls += 1
        let waiters = openWaiters
        openWaiters = []
        for waiter in waiters { waiter.resume() }
        if gateClosed {
            await withCheckedContinuation { gateWaiters.append($0) }
        }
        // A cancelled pass stops here, so a test can tell whether cancellation reached it.
        try Task.checkCancellation()
        let handle = await server.openSnapshot()
        guard let shape = reportedShape else { return handle }
        return SnapshotHandle(id: handle.id, root: handle.root, shape: shape, recordCount: handle.recordCount)
    }

    func nodeHashes(_ paths: [NodePath], in snapshot: SnapshotHandle) async throws -> [NodePath: Digest] {
        nodeHashCalls += 1
        if alwaysExpire { throw ReplicaSourceError.snapshotExpired }
        if expiriesLeft > 0, nodeHashCalls > nodeExpiryAfterCalls {
            expiriesLeft -= 1
            if hashesReturnedAtExpiry == nil { hashesReturnedAtExpiry = hashesReturned }
            throw ReplicaSourceError.snapshotExpired
        }
        let answer = try await server.nodeHashes(paths, in: snapshot)
        let final = nodeRewrite?(paths.first?.level ?? 0, answer) ?? answer
        hashesReturned += final.count
        metadataBytesReturned += final.count * Digest.byteCount
        return final
    }

    func bucketEntries(_ buckets: [Int], in snapshot: SnapshotHandle) async throws -> [Int: [RecordKey: Digest]] {
        bucketCalls += 1
        if bucketExpiriesLeft > 0, bucketCalls > bucketExpiryAfterCalls {
            bucketExpiriesLeft -= 1
            throw ReplicaSourceError.snapshotExpired
        }
        let answer = try await server.bucketEntries(buckets, in: snapshot)
        let final = bucketRewrite?(answer) ?? answer
        bucketsReturned += final.count
        entriesReturned += final.values.reduce(0) { $0 + $1.count }
        for entries in final.values {
            for key in entries.keys { metadataBytesReturned += key.utf8.count + Digest.byteCount }
        }
        return final
    }

    func payloads(for keys: [RecordKey], in snapshot: SnapshotHandle) async throws -> [RecordKey: Data] {
        payloadCalls += 1
        if payloadExpiriesLeft > 0, payloadCalls > payloadExpiryAfterCalls {
            payloadExpiriesLeft -= 1
            await beforePayloadExpiry?()
            throw ReplicaSourceError.snapshotExpired
        }
        let answer = try await server.payloads(for: keys, in: snapshot)
        return payloadRewrite?(payloadCalls, answer) ?? answer
    }
}

/// A store that can be told to fail, or to drop upserts while claiming success (a broken
/// store, used to show the tree is rebuilt from the store on open).
actor FlakyStore: ReplicaStore {
    private(set) var payloads: [RecordKey: Data]
    private var failNext = false
    private var dropUpserts = false
    private(set) var applyCalls = 0

    init(payloads: [RecordKey: Data] = [:]) {
        self.payloads = payloads
    }

    func failNextApply() { failNext = true }
    func setDropUpserts(_ drop: Bool) { dropUpserts = drop }

    func loadDigests() -> [RecordKey: Digest] { payloads.mapValues { Digest.of($0) } }

    struct Failure: Error {}

    func apply(upserts: [RecordKey: Data], deletes: [RecordKey]) throws {
        applyCalls += 1
        if failNext {
            failNext = false
            throw Failure()
        }
        for key in deletes { payloads[key] = nil }
        if !dropUpserts { payloads.merge(upserts) { _, new in new } }
    }
}
