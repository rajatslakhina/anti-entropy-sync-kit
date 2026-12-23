import CryptoKit
import Foundation

/// A SHA-256 digest: exactly 32 bytes, compared by value.
public struct Digest: Hashable, Sendable, CustomStringConvertible {
    /// The digest length in bytes.
    public static let byteCount = 32

    /// The 32 digest bytes.
    public let bytes: [UInt8]

    /// Wraps existing digest bytes. Returns `nil` unless `bytes` is exactly 32 bytes long.
    public init?(bytes: [UInt8]) {
        guard bytes.count == Self.byteCount else { return nil }
        self.bytes = bytes
    }

    init(_ digest: SHA256.Digest) {
        bytes = Array(digest)
    }

    /// The SHA-256 digest of `data`. A record's digest is always the digest of its payload bytes,
    /// which is what lets a replica check every payload it downloads against the tree.
    public static func of(_ data: some DataProtocol) -> Digest {
        Digest(SHA256.hash(data: data))
    }

    /// All 32 bytes as lowercase hex.
    public var hex: String {
        bytes.map { byte in
            let digits = String(byte, radix: 16)
            return byte < 0x10 ? "0" + digits : digits
        }.joined()
    }

    /// The first 8 hex digits, for logs and UI.
    public var description: String { String(hex.prefix(8)) }
}

/// A record's identity: its exact UTF-8 bytes.
///
/// Swift's `String ==` treats canonically equivalent strings as equal ("é" as one scalar and
/// "e" followed by a combining accent). Those two spellings have different bytes, so they hash
/// to different buckets. Keying on the bytes keeps the tree and the key's identity in step:
/// two keys are the same key exactly when their bytes are the same.
public struct RecordKey: Hashable, Comparable, Sendable, CustomStringConvertible {
    /// The key's bytes.
    public let utf8: [UInt8]

    public init(_ string: String) {
        utf8 = Array(string.utf8)
    }

    public init(utf8: [UInt8]) {
        self.utf8 = utf8
    }

    /// Byte-wise order, independent of locale and of Unicode normalization.
    public static func < (lhs: RecordKey, rhs: RecordKey) -> Bool {
        lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
    }

    public var description: String { String(decoding: utf8, as: UTF8.self) }
}

/// Why a `TreeShape` could not be made.
public enum TreeShapeError: Error, Equatable, Sendable {
    /// `fanoutBits` must be in 1...8 (2 to 256 children per node).
    case fanoutBitsOutOfRange(Int)
    /// `depth` must be in 1...16.
    case depthOutOfRange(Int)
    /// `fanoutBits * depth` must be at most `TreeShape.maximumLeafBits`.
    case tooManyBuckets(leafBits: Int)
}

/// The fixed shape both sides of a reconciliation must share.
///
/// A key goes into the bucket named by the first `fanoutBits * depth` bits of SHA-256(key).
/// The shape does not depend on the data, so the server and the replica build trees whose
/// nodes line up one to one, and a node's hash can be compared without sending the subtree.
public struct TreeShape: Hashable, Sendable, CustomStringConvertible {
    /// At most 2^16 = 65,536 buckets. A larger tree costs more memory than a phone-sized
    /// replica needs.
    public static let maximumLeafBits = 16

    /// log2 of the number of children per internal node.
    public let fanoutBits: Int
    /// Levels below the root. Buckets live at level `depth`.
    public let depth: Int

    /// Throws `TreeShapeError` when the shape is out of range.
    public init(fanoutBits: Int, depth: Int) throws {
        guard (1...8).contains(fanoutBits) else { throw TreeShapeError.fanoutBitsOutOfRange(fanoutBits) }
        // Checked before multiplying, so `fanoutBits * depth` cannot overflow for a huge depth.
        guard (1...Self.maximumLeafBits).contains(depth) else { throw TreeShapeError.depthOutOfRange(depth) }
        let leafBits = fanoutBits * depth
        guard leafBits <= Self.maximumLeafBits else { throw TreeShapeError.tooManyBuckets(leafBits: leafBits) }
        self.fanoutBits = fanoutBits
        self.depth = depth
    }

    private init(checkedFanoutBits: Int, depth: Int) {
        fanoutBits = checkedFanoutBits
        self.depth = depth
    }

    /// 16 children per node, 3 levels: 4,096 buckets, about one bucket per record for a
    /// replica of a few thousand records.
    public static let standard = TreeShape(checkedFanoutBits: 4, depth: 3)

    /// Children per internal node.
    public var fanout: Int { 1 << fanoutBits }
    /// Bits of the key hash used to pick a bucket.
    public var leafBits: Int { fanoutBits * depth }
    /// Number of buckets (nodes at level `depth`).
    public var bucketCount: Int { 1 << leafBits }

    /// Nodes at `level`, or 0 when `level` is outside 0...depth.
    public func nodeCount(atLevel level: Int) -> Int {
        guard (0...depth).contains(level) else { return 0 }
        return 1 << (fanoutBits * level)
    }

    /// Whether `path` names a node of this shape.
    public func contains(_ path: NodePath) -> Bool {
        path.index >= 0 && path.index < nodeCount(atLevel: path.level)
    }

    /// The bucket `key` belongs in: the first `leafBits` bits of SHA-256(key bytes).
    public func bucket(for key: RecordKey) -> Int {
        let hash = Digest.of(key.utf8).bytes
        // A SHA-256 digest always has 32 bytes, so indices 0...2 exist.
        let top24 = (Int(hash[0]) << 16) | (Int(hash[1]) << 8) | Int(hash[2])
        // leafBits is in 1...16, so the shift is in 8...23.
        return top24 >> (24 - leafBits)
    }

    /// The children of `path`, or an empty array when `path` is a bucket or not in this shape.
    public func children(of path: NodePath) -> [NodePath] {
        guard contains(path), path.level < depth else { return [] }
        let first = path.index << fanoutBits
        return (0..<fanout).map { NodePath(level: path.level + 1, index: first + $0) }
    }

    public var description: String { "\(fanout)-ary, depth \(depth), \(bucketCount) buckets" }
}

/// A node position: `level` 0 is the root, `level == depth` is a bucket.
public struct NodePath: Hashable, Comparable, Sendable, CustomStringConvertible {
    public let level: Int
    public let index: Int

    public init(level: Int, index: Int) {
        self.level = level
        self.index = index
    }

    public static let root = NodePath(level: 0, index: 0)

    public static func < (lhs: NodePath, rhs: NodePath) -> Bool {
        (lhs.level, lhs.index) < (rhs.level, rhs.index)
    }

    public var description: String { "L\(level)#\(index)" }
}
