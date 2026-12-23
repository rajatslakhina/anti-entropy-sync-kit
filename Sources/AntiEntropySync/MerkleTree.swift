import CryptoKit
import Foundation

/// A fixed-shape Merkle tree over a set of (key, digest) entries.
///
/// The same type runs on both sides: the server builds one per snapshot and answers hash
/// requests from it; the replica keeps one over its local store and compares level by level.
///
/// Hashing (domain-separated, so a bucket hash can never be passed off as an internal hash):
/// - bucket = SHA-256(0x00 ‖ for each entry in byte order of key: UInt64-BE(key length) ‖ key ‖ digest)
/// - internal node = SHA-256(0x01 ‖ child hashes, in index order)
///
/// Updates are eager: `upsert` and `remove` rehash one bucket and its `depth` ancestors, so
/// every hash the tree returns is always current.
public struct MerkleTree: Sendable, Equatable {
    public let shape: TreeShape
    private var buckets: [Int: [RecordKey: Digest]]
    /// `levels[l]` holds every node hash at level l; `levels[shape.depth]` holds bucket hashes.
    private var levels: [[Digest]]
    /// Number of entries.
    public private(set) var count: Int

    /// The hash of a bucket with no entries.
    public static let emptyBucketHash = bucketHash(of: [:])

    /// Builds the tree over `entries` in one pass.
    public init(shape: TreeShape, entries: [RecordKey: Digest] = [:]) {
        self.shape = shape
        var grouped: [Int: [RecordKey: Digest]] = [:]
        for (key, digest) in entries {
            grouped[shape.bucket(for: key), default: [:]][key] = digest
        }
        buckets = grouped
        count = entries.count
        var leaf = [Digest](repeating: Self.emptyBucketHash, count: shape.bucketCount)
        for (bucket, bucketEntries) in grouped {
            // `shape.bucket(for:)` always returns an index below `bucketCount`.
            leaf[bucket] = Self.bucketHash(of: bucketEntries)
        }
        var built: [[Digest]] = [leaf]
        var below = leaf
        for level in stride(from: shape.depth - 1, through: 0, by: -1) {
            let width = shape.nodeCount(atLevel: level)
            var row: [Digest] = []
            row.reserveCapacity(width)
            for index in 0..<width {
                let first = index << shape.fanoutBits
                row.append(Self.internalHash(of: below[first..<(first + shape.fanout)]))
            }
            built.insert(row, at: 0)
            below = row
        }
        levels = built
    }

    /// The root hash. Two trees of the same shape have the same root exactly when they hold
    /// the same entries (up to SHA-256 collisions).
    public var root: Digest {
        // `levels` always has depth + 1 rows and row 0 always has one node (see `init`).
        levels[0][0]
    }

    /// The hash at `path`, or `nil` when `path` is not a node of this shape.
    public func hash(at path: NodePath) -> Digest? {
        guard shape.contains(path) else { return nil }
        return levels[path.level][path.index]
    }

    /// The entries in `bucket`; empty when the bucket is empty or out of range.
    public func entries(inBucket bucket: Int) -> [RecordKey: Digest] {
        buckets[bucket] ?? [:]
    }

    /// The digest stored for `key`, if any.
    public func digest(for key: RecordKey) -> Digest? {
        buckets[shape.bucket(for: key)]?[key]
    }

    /// Every entry. O(count).
    public var allEntries: [RecordKey: Digest] {
        var all: [RecordKey: Digest] = [:]
        all.reserveCapacity(count)
        for bucketEntries in buckets.values {
            all.merge(bucketEntries) { _, new in new }
        }
        return all
    }

    /// Inserts or replaces `key`'s digest.
    public mutating func upsert(_ key: RecordKey, digest: Digest) {
        let bucket = shape.bucket(for: key)
        let previous = buckets[bucket, default: [:]].updateValue(digest, forKey: key)
        if previous == nil { count += 1 }
        rehash(bucket: bucket)
    }

    /// Removes `key`. Returns whether it was present.
    @discardableResult
    public mutating func remove(_ key: RecordKey) -> Bool {
        let bucket = shape.bucket(for: key)
        guard buckets[bucket]?.removeValue(forKey: key) != nil else { return false }
        if buckets[bucket]?.isEmpty == true { buckets[bucket] = nil }
        count -= 1
        rehash(bucket: bucket)
        return true
    }

    private mutating func rehash(bucket: Int) {
        levels[shape.depth][bucket] = Self.bucketHash(of: buckets[bucket] ?? [:])
        var index = bucket
        for level in stride(from: shape.depth - 1, through: 0, by: -1) {
            index >>= shape.fanoutBits
            let first = index << shape.fanoutBits
            levels[level][index] = Self.internalHash(of: levels[level + 1][first..<(first + shape.fanout)])
        }
    }

    /// The hash of a bucket holding `entries`. Order-independent: entries are hashed in byte
    /// order of their keys.
    public static func bucketHash(of entries: [RecordKey: Digest]) -> Digest {
        var hasher = SHA256()
        hasher.update(data: [0x00])
        for key in entries.keys.sorted() {
            // `key` comes from `entries.keys`, so the lookup always succeeds.
            guard let digest = entries[key] else { continue }
            withUnsafeBytes(of: UInt64(key.utf8.count).bigEndian) { hasher.update(bufferPointer: $0) }
            hasher.update(data: key.utf8)
            hasher.update(data: digest.bytes)
        }
        return Digest(hasher.finalize())
    }

    /// The hash of an internal node whose children have `children` hashes, in index order.
    public static func internalHash(of children: ArraySlice<Digest>) -> Digest {
        var hasher = SHA256()
        hasher.update(data: [0x01])
        for child in children {
            hasher.update(data: child.bytes)
        }
        return Digest(hasher.finalize())
    }
}
