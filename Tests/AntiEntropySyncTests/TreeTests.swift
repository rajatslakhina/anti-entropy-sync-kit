@testable import AntiEntropySync
import XCTest

final class TreeShapeTests: XCTestCase {
    func testFanoutBitsBoundaries() throws {
        XCTAssertThrowsError(try TreeShape(fanoutBits: 0, depth: 1)) {
            XCTAssertEqual($0 as? TreeShapeError, .fanoutBitsOutOfRange(0))
        }
        XCTAssertEqual(try TreeShape(fanoutBits: 1, depth: 1).fanout, 2)
        XCTAssertEqual(try TreeShape(fanoutBits: 8, depth: 1).fanout, 256)
        XCTAssertThrowsError(try TreeShape(fanoutBits: 9, depth: 1)) {
            XCTAssertEqual($0 as? TreeShapeError, .fanoutBitsOutOfRange(9))
        }
    }

    func testDepthBoundaries() throws {
        XCTAssertThrowsError(try TreeShape(fanoutBits: 1, depth: 0)) {
            XCTAssertEqual($0 as? TreeShapeError, .depthOutOfRange(0))
        }
        XCTAssertEqual(try TreeShape(fanoutBits: 1, depth: 16).bucketCount, 65_536)
        XCTAssertThrowsError(try TreeShape(fanoutBits: 1, depth: 17)) {
            XCTAssertEqual($0 as? TreeShapeError, .depthOutOfRange(17))
        }
        // A huge depth must throw, not overflow `fanoutBits * depth`.
        XCTAssertThrowsError(try TreeShape(fanoutBits: 8, depth: Int.max)) {
            XCTAssertEqual($0 as? TreeShapeError, .depthOutOfRange(Int.max))
        }
    }

    func testLeafBitsBoundary() throws {
        XCTAssertEqual(try TreeShape(fanoutBits: 8, depth: 2).leafBits, 16)
        XCTAssertEqual(try TreeShape(fanoutBits: 4, depth: 4).bucketCount, 65_536)
        XCTAssertThrowsError(try TreeShape(fanoutBits: 3, depth: 6)) {
            XCTAssertEqual($0 as? TreeShapeError, .tooManyBuckets(leafBits: 18))
        }
        XCTAssertThrowsError(try TreeShape(fanoutBits: 8, depth: 3)) {
            XCTAssertEqual($0 as? TreeShapeError, .tooManyBuckets(leafBits: 24))
        }
    }

    func testStandardShape() {
        XCTAssertEqual(TreeShape.standard.fanout, 16)
        XCTAssertEqual(TreeShape.standard.depth, 3)
        XCTAssertEqual(TreeShape.standard.bucketCount, 4_096)
    }

    func testBucketIsTheTopBitsOfTheKeyHash() throws {
        // Golden values from Python: hashlib.sha256(key).digest()[:3], shifted right by 24 - leafBits.
        let key = RecordKey("kb/article-0000#chunk-00") // prefix 6dc81f
        XCTAssertEqual(TreeShape.standard.bucket(for: key), 1_756)
        XCTAssertEqual(try TreeShape(fanoutBits: 8, depth: 2).bucket(for: key), 28_104)
        XCTAssertEqual(try TreeShape(fanoutBits: 1, depth: 1).bucket(for: key), 0)
        XCTAssertEqual(try TreeShape(fanoutBits: 1, depth: 1).bucket(for: RecordKey("alpha")), 1) // prefix 8ed3f6
        XCTAssertEqual(TreeShape.standard.bucket(for: RecordKey("alpha")), 2_285)
    }

    func testNodeCountOutsideTheTreeIsZero() {
        let shape = TreeShape.standard
        XCTAssertEqual(shape.nodeCount(atLevel: -1), 0)
        XCTAssertEqual(shape.nodeCount(atLevel: 0), 1)
        XCTAssertEqual(shape.nodeCount(atLevel: 3), 4_096)
        XCTAssertEqual(shape.nodeCount(atLevel: 4), 0)
    }

    func testChildren() {
        let shape = TreeShape.standard
        XCTAssertEqual(shape.children(of: .root).map(\.index), Array(0..<16))
        XCTAssertEqual(shape.children(of: NodePath(level: 2, index: 255)).first, NodePath(level: 3, index: 4_080))
        XCTAssertEqual(shape.children(of: NodePath(level: 2, index: 255)).last, NodePath(level: 3, index: 4_095))
        XCTAssertTrue(shape.children(of: NodePath(level: 3, index: 0)).isEmpty, "buckets have no children")
        XCTAssertTrue(shape.children(of: NodePath(level: 1, index: 16)).isEmpty, "index out of range")
        XCTAssertTrue(shape.children(of: NodePath(level: -1, index: 0)).isEmpty, "level out of range")
    }

    func testContainsAtTheEdges() {
        let shape = TreeShape.standard
        XCTAssertTrue(shape.contains(NodePath(level: 1, index: 15)))
        XCTAssertFalse(shape.contains(NodePath(level: 1, index: 16)))
        XCTAssertFalse(shape.contains(NodePath(level: 1, index: -1)))
        XCTAssertFalse(shape.contains(NodePath(level: 4, index: 0)))
    }
}

final class MerkleTreeTests: XCTestCase {
    private func entries(_ count: Int) -> [RecordKey: Digest] {
        sampleRecords(count).mapValues { Digest.of($0) }
    }

    func testRootDoesNotDependOnInsertionOrder() {
        let all = entries(500)
        let bulk = MerkleTree(shape: .standard, entries: all)
        var incremental = MerkleTree(shape: .standard)
        for key in all.keys.sorted().reversed() {
            if let digest = all[key] { incremental.upsert(key, digest: digest) }
        }
        XCTAssertEqual(incremental.root, bulk.root)
        XCTAssertEqual(incremental, bulk)
        XCTAssertEqual(incremental.count, 500)
    }

    func testChangingOneDigestChangesTheRoot() throws {
        let all = entries(500)
        var tree = MerkleTree(shape: .standard, entries: all)
        let before = tree.root
        tree.upsert(RecordKey("doc-17"), digest: Digest.of(data("edited")))
        XCTAssertNotEqual(tree.root, before)
        XCTAssertEqual(tree.count, 500, "replacing a digest does not change the count")
    }

    func testIncrementalUpdatesMatchAFreshBuildAtEveryNode() {
        var model = entries(800)
        var tree = MerkleTree(shape: .standard, entries: model)
        for index in stride(from: 0, to: 800, by: 7) {
            let key = RecordKey("doc-\(index)")
            if index % 2 == 0 {
                model[key] = nil
                tree.remove(key)
            } else {
                let digest = Digest.of(data("v2 \(index)"))
                model[key] = digest
                tree.upsert(key, digest: digest)
            }
        }
        let fresh = MerkleTree(shape: .standard, entries: model)
        for level in 0...TreeShape.standard.depth {
            XCTAssertEqual(differingNodes(tree, fresh, level: level), 0, "level \(level)")
        }
        XCTAssertEqual(tree.count, model.count)
    }

    func testUpsertThenRemoveRestoresTheRoot() {
        var tree = MerkleTree(shape: .standard, entries: entries(50))
        let before = tree.root
        tree.upsert(RecordKey("new"), digest: Digest.of(data("x")))
        XCTAssertNotEqual(tree.root, before)
        XCTAssertTrue(tree.remove(RecordKey("new")))
        XCTAssertEqual(tree.root, before)
        XCTAssertEqual(tree.count, 50)
        XCTAssertEqual(tree, MerkleTree(shape: .standard, entries: entries(50)), "no empty bucket left behind")
    }

    func testRemovingAMissingKeyChangesNothing() {
        var tree = MerkleTree(shape: .standard, entries: entries(10))
        let before = tree
        XCTAssertFalse(tree.remove(RecordKey("absent")))
        XCTAssertEqual(tree, before)
    }

    func testEmptyTreeHasEmptyBucketsEverywhere() {
        let tree = MerkleTree(shape: .standard)
        XCTAssertEqual(tree.hash(at: NodePath(level: 3, index: 4_095)), MerkleTree.emptyBucketHash)
        XCTAssertEqual(tree.count, 0)
        XCTAssertTrue(tree.entries(inBucket: 0).isEmpty)
        XCTAssertTrue(tree.entries(inBucket: -1).isEmpty)
        XCTAssertTrue(tree.entries(inBucket: 4_096).isEmpty)
    }

    func testHashAtPathsOutsideTheTreeIsNil() {
        let tree = MerkleTree(shape: .standard)
        XCTAssertNil(tree.hash(at: NodePath(level: -1, index: 0)))
        XCTAssertNil(tree.hash(at: NodePath(level: 4, index: 0)))
        XCTAssertNil(tree.hash(at: NodePath(level: 2, index: 256)))
        XCTAssertNil(tree.hash(at: NodePath(level: 2, index: -1)))
        XCTAssertNotNil(tree.hash(at: NodePath(level: 2, index: 255)))
    }

    func testCanonicallyEquivalentKeysAreDifferentRecords() {
        let composed = "caf\u{E9}"
        let decomposed = "cafe\u{301}"
        XCTAssertEqual(composed, decomposed, "Swift strings compare these as equal")
        XCTAssertNotEqual(RecordKey(composed), RecordKey(decomposed))
        var tree = MerkleTree(shape: .standard)
        tree.upsert(RecordKey(composed), digest: Digest.of(data("1")))
        tree.upsert(RecordKey(decomposed), digest: Digest.of(data("2")))
        XCTAssertEqual(tree.count, 2)
        XCTAssertEqual(tree.digest(for: RecordKey(composed)), Digest.of(data("1")))
        XCTAssertEqual(tree.digest(for: RecordKey(decomposed)), Digest.of(data("2")))
    }

    func testBucketAndInternalHashesAreDomainSeparated() {
        // Same (empty) input, different prefix byte: the hashes must differ.
        XCTAssertNotEqual(MerkleTree.bucketHash(of: [:]), MerkleTree.internalHash(of: []))
    }

    func testHashFormatMatchesGoldenVectors() {
        // Computed with Python's hashlib, independently of this code:
        // bucket   = sha256(0x00 || u64be(1) || "a" || sha256("x") || u64be(2) || "bb" || sha256("y"))
        // empty    = sha256(0x00)
        // internal = sha256(0x01 || empty || sha256("x"))
        let x = Digest.of(data("x"))
        let y = Digest.of(data("y"))
        // Entries given out of order: the hash sorts them by key bytes.
        XCTAssertEqual(MerkleTree.bucketHash(of: [RecordKey("bb"): y, RecordKey("a"): x]).hex,
                       "8e1adda9030ae747c11f2f41116227f64d41c22e4e8296e5eb879d627b372ba0")
        XCTAssertEqual(MerkleTree.emptyBucketHash.hex,
                       "6e340b9cffb37a989ca544e6bb780a2c78901d3fb33738768511a30617afa01d")
        XCTAssertEqual(MerkleTree.internalHash(of: [MerkleTree.emptyBucketHash, x]).hex,
                       "01b15172ec0687cb83e8b3ed787df962ba28b6114aaadeb8ad9da2545a4ee3c3")
    }

    func testDigestInitRejectsWrongLengths() {
        XCTAssertNil(Digest(bytes: [UInt8](repeating: 0, count: 31)))
        XCTAssertNil(Digest(bytes: [UInt8](repeating: 0, count: 33)))
        XCTAssertNotNil(Digest(bytes: [UInt8](repeating: 0, count: 32)))
    }

    func testDigestHexIsPaddedAndFull() throws {
        let digest = try XCTUnwrap(Digest(bytes: [0x0a] + [UInt8](repeating: 0xff, count: 31)))
        XCTAssertEqual(digest.hex.count, 64)
        XCTAssertTrue(digest.hex.hasPrefix("0aff"))
        XCTAssertEqual(digest.description, "0affffff")
        let edge = try XCTUnwrap(Digest(bytes: [0x0f, 0x10] + [UInt8](repeating: 0, count: 30)))
        XCTAssertTrue(edge.hex.hasPrefix("0f1000"), "0x0f is padded, 0x10 is not")
    }

    func testAllEntries() {
        let all = entries(60)
        XCTAssertEqual(MerkleTree(shape: .standard, entries: all).allEntries, all)
        XCTAssertTrue(MerkleTree(shape: .standard).allEntries.isEmpty)
    }

    func testRecordKeyOrderIsBytewise() {
        XCTAssertLessThan(RecordKey("Z"), RecordKey("a"), "0x5A < 0x61")
        XCTAssertLessThan(RecordKey("a"), RecordKey("ab"))
        XCTAssertFalse(RecordKey("a") < RecordKey("a"))
    }
}

final class HelperTests: XCTestCase {
    func testSaturatingAdd() {
        XCTAssertEqual(Saturating.add(Int.max, 1), Int.max)
        XCTAssertEqual(Saturating.add(Int.min, -1), Int.min)
        XCTAssertEqual(Saturating.add(Int.max - 1, 1), Int.max)
        XCTAssertEqual(Saturating.add(2, 3), 5)
    }

    func testSaturatingMultiply() {
        XCTAssertEqual(Saturating.multiply(Int.max, 2), Int.max)
        XCTAssertEqual(Saturating.multiply(Int.max, -2), Int.min)
        XCTAssertEqual(Saturating.multiply(Int.min, -1), Int.max)
        XCTAssertEqual(Saturating.multiply(-3, 4), -12)
        XCTAssertEqual(Saturating.multiply(Int.min, 2), Int.min)
    }

    func testChunked() {
        XCTAssertEqual([1, 2, 3, 4, 5].chunked(2), [[1, 2], [3, 4], [5]])
        XCTAssertEqual([1, 2].chunked(0), [[1], [2]], "a size below 1 is treated as 1")
        XCTAssertEqual([1, 2].chunked(-4), [[1], [2]])
        XCTAssertEqual([Int]().chunked(3), [])
        XCTAssertEqual([1, 2, 3].chunked(3), [[1, 2, 3]])
    }

    func testConfigurationClamps() {
        let zero = ReconcilerConfiguration(maxPathsPerRequest: 0, maxRecordsPerRequest: 0, maxRecordsPerPass: 0, maxRestarts: -1)
        XCTAssertEqual(zero.maxPathsPerRequest, 1)
        XCTAssertEqual(zero.maxRecordsPerRequest, 1)
        XCTAssertEqual(zero.maxRecordsPerPass, 1)
        XCTAssertEqual(zero.maxRestarts, 0)
        let one = ReconcilerConfiguration(maxPathsPerRequest: 1, maxRecordsPerRequest: 1, maxRecordsPerPass: 1, maxRestarts: 0)
        XCTAssertEqual(one, zero)
        let two = ReconcilerConfiguration(maxPathsPerRequest: 2, maxRecordsPerRequest: 2, maxRecordsPerPass: 2, maxRestarts: 1)
        XCTAssertEqual(two.maxPathsPerRequest, 2)
        XCTAssertEqual(two.maxRecordsPerRequest, 2)
        XCTAssertEqual(two.maxRecordsPerPass, 2)
        XCTAssertEqual(two.maxRestarts, 1)
    }
}
