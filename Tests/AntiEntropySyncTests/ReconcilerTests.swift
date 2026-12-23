@testable import AntiEntropySync
import Foundation
import XCTest

final class ReconcilerTests: XCTestCase {
    private struct Rig {
        let server: InMemoryReplicaSource
        let source: ScriptedSource
        let store: FlakyStore
        let reconciler: Reconciler
    }

    private func rig(
        server records: [RecordKey: Data],
        local: [RecordKey: Data] = [:],
        shape: TreeShape = .standard,
        configuration: ReconcilerConfiguration = ReconcilerConfiguration(),
        retainedSnapshots: Int = 2
    ) async throws -> Rig {
        let server = InMemoryReplicaSource(shape: shape, payloads: records, retainedSnapshots: retainedSnapshots)
        let source = ScriptedSource(server: server)
        let store = FlakyStore(payloads: local)
        let reconciler = try await Reconciler(store: store, source: source, shape: shape, configuration: configuration)
        return Rig(server: server, source: source, store: store, reconciler: reconciler)
    }

    // MARK: Convergence and cost

    func testEmptyReplicaDownloadsEverything() async throws {
        let records = sampleRecords(300)
        let rig = try await rig(server: records)
        let report = try await rig.reconciler.reconcile()
        XCTAssertEqual(report.outcome, .converged)
        XCTAssertEqual(report.recordsFetched, 300)
        XCTAssertEqual(report.recordsDeleted, 0)
        XCTAssertEqual(report.payloadBytes, records.values.reduce(0) { $0 + $1.count })
        let stored = await rig.store.payloads
        XCTAssertEqual(stored, records)
        let localRoot = await rig.reconciler.localRoot
        let serverRoot = await rig.server.currentTree.root
        XCTAssertEqual(localRoot, serverRoot)
    }

    func testMatchingRootsCostOneRequest() async throws {
        let records = sampleRecords(100)
        let rig = try await rig(server: records, local: records)
        let report = try await rig.reconciler.reconcile()
        XCTAssertEqual(report.outcome, .alreadyInSync)
        XCTAssertEqual(report.roundTrips, 1)
        XCTAssertEqual(report.nodeHashesReceived, 0)
        XCTAssertEqual(report.recordsFetched, 0)
        let calls = await rig.source.nodeHashCalls
        XCTAssertEqual(calls, 0)
    }

    func testFewChangesCostDepthPlusThreeRequestsAndFetchOnlyTheChanges() async throws {
        let records = sampleRecords(2_000)
        let rig = try await rig(server: records, local: records)
        let localBefore = await rig.reconciler.localTree
        await rig.server.write([
            RecordKey("doc-5"): data("edited 5"),
            RecordKey("doc-900"): data("edited 900"),
            RecordKey("doc-1999"): data("edited 1999"),
        ])
        let serverTree = await rig.server.currentTree

        let report = try await rig.reconciler.reconcile()

        XCTAssertEqual(report.outcome, .converged)
        XCTAssertEqual(report.recordsFetched, 3)
        // snapshot + one request per level (3) + one bucket listing + one payload batch.
        XCTAssertEqual(report.roundTrips, 6)
        // Children of the root, then children of each differing node at levels 1 and 2.
        let expectedHashes = 16 * (1 + differingNodes(serverTree, localBefore, level: 1)
            + differingNodes(serverTree, localBefore, level: 2))
        XCTAssertEqual(report.nodeHashesReceived, expectedHashes)
        XCTAssertEqual(report.bucketsListed, differingNodes(serverTree, localBefore, level: 3))
        XCTAssertLessThanOrEqual(report.nodeHashesReceived, 16 * 7)
        let stored = await rig.store.payloads
        XCTAssertEqual(stored[RecordKey("doc-900")], data("edited 900"))
    }

    func testDeletesOnTheServerAreDeletedLocally() async throws {
        let records = sampleRecords(200)
        let rig = try await rig(server: records, local: records)
        let deletes: [RecordKey: Data?] = [RecordKey("doc-3"): nil, RecordKey("doc-150"): nil]
        await rig.server.write(deletes)
        let report = try await rig.reconciler.reconcile()
        XCTAssertEqual(report.outcome, .converged)
        XCTAssertEqual(report.recordsDeleted, 2)
        XCTAssertEqual(report.recordsFetched, 0)
        let stored = await rig.store.payloads
        XCTAssertNil(stored[RecordKey("doc-3")])
        XCTAssertNil(stored[RecordKey("doc-150")])
        XCTAssertEqual(stored.count, 198)
        // The tree must follow the deletes too, or the next pass would see a difference.
        let localRoot = await rig.reconciler.localRoot
        let serverRoot = await rig.server.currentTree.root
        XCTAssertEqual(localRoot, serverRoot)
        let next = try await rig.reconciler.reconcile()
        XCTAssertEqual(next.outcome, .alreadyInSync)
    }

    func testDeletesAreAppliedInBatchesOfMaxRecordsPerRequest() async throws {
        let records = sampleRecords(20)
        let rig = try await rig(server: records, local: records, configuration: ReconcilerConfiguration(maxRecordsPerRequest: 2))
        var deletes: [RecordKey: Data?] = [:]
        for index in 0..<5 { deletes[RecordKey("doc-\(index)")] = .some(nil) }
        await rig.server.write(deletes)
        let report = try await rig.reconciler.reconcile()
        XCTAssertEqual(report.outcome, .converged)
        XCTAssertEqual(report.recordsDeleted, 5)
        let applyCalls = await rig.store.applyCalls
        XCTAssertEqual(applyCalls, 3, "5 deletes in batches of 2")
    }

    func testAFailedDeleteBatchLeavesTheTreeUnchanged() async throws {
        let records = sampleRecords(30)
        var local = records
        local[RecordKey("stale")] = data("left over")
        let rig = try await rig(server: records, local: local)
        let before = await rig.reconciler.localTree
        await rig.store.failNextApply()
        do {
            _ = try await rig.reconciler.reconcile()
            XCTFail("expected the store's error")
        } catch {
            XCTAssertTrue(error is FlakyStore.Failure)
        }
        let after = await rig.reconciler.localTree
        XCTAssertEqual(after, before, "the tree changes only after the store accepts the batch")
        let report = try await rig.reconciler.reconcile()
        XCTAssertEqual(report.recordsDeleted, 1)
        XCTAssertEqual(report.outcome, .converged)
    }

    func testARecordOnlyTheReplicaHasIsDeleted() async throws {
        let records = sampleRecords(50)
        var local = records
        local[RecordKey("stale")] = data("left over")
        let rig = try await rig(server: records, local: local)
        let report = try await rig.reconciler.reconcile()
        XCTAssertEqual(report.outcome, .converged)
        XCTAssertEqual(report.recordsDeleted, 1)
        let stored = await rig.store.payloads
        XCTAssertEqual(stored, records)
        let localCount = await rig.reconciler.localCount
        XCTAssertEqual(localCount, 50)
        let next = try await rig.reconciler.reconcile()
        XCTAssertEqual(next.outcome, .alreadyInSync)
    }

    func testCanonicallyEquivalentKeysSyncAsTwoRecords() async throws {
        let records: [RecordKey: Data] = [RecordKey("caf\u{E9}"): data("one"), RecordKey("cafe\u{301}"): data("two")]
        let rig = try await rig(server: records)
        let report = try await rig.reconciler.reconcile()
        XCTAssertEqual(report.recordsFetched, 2)
        let stored = await rig.store.payloads
        XCTAssertEqual(stored, records)
    }

    func testOnePathPerRequestStillConvergesAndCountsEveryRequest() async throws {
        let records = sampleRecords(500)
        let configuration = ReconcilerConfiguration(maxPathsPerRequest: 1, maxRecordsPerRequest: 1)
        let rig = try await rig(server: records, local: records, configuration: configuration)
        let localBefore = await rig.reconciler.localTree
        await rig.server.write([RecordKey("doc-1"): data("x"), RecordKey("doc-2"): data("y")])
        let serverTree = await rig.server.currentTree
        let report = try await rig.reconciler.reconcile()
        XCTAssertEqual(report.outcome, .converged)
        let d1 = differingNodes(serverTree, localBefore, level: 1)
        let d2 = differingNodes(serverTree, localBefore, level: 2)
        let d3 = differingNodes(serverTree, localBefore, level: 3)
        XCTAssertEqual(report.roundTrips, 1 + 16 * (1 + d1 + d2) + d3 + 2)
    }

    // MARK: Budget

    func testBudgetSplitsTheWorkAcrossPasses() async throws {
        let records = sampleRecords(300)
        let rig = try await rig(server: records, local: records, configuration: ReconcilerConfiguration(maxRecordsPerPass: 3))
        var changes: [RecordKey: Data?] = [:]
        for index in 0..<7 { changes[RecordKey("doc-\(index)")] = data("v2 \(index)") }
        await rig.server.write(changes)

        let first = try await rig.reconciler.reconcile()
        XCTAssertEqual(first.outcome, .partial(remainingUpserts: 4))
        XCTAssertEqual(first.recordsFetched, 3)
        let second = try await rig.reconciler.reconcile()
        XCTAssertEqual(second.outcome, .partial(remainingUpserts: 1))
        let third = try await rig.reconciler.reconcile()
        XCTAssertEqual(third.outcome, .converged)
        XCTAssertEqual(third.recordsFetched, 1)
        let stored = await rig.store.payloads
        let serverPayloads = await rig.server.currentPayloads
        XCTAssertEqual(stored, serverPayloads)
    }

    func testCountsIncludeChunksReceivedBeforeARestart() async throws {
        // 16 paths per request: level 2 (256 paths) takes 16 requests; the third node-hash
        // request (level 2, chunk 2) expires after chunk 1's hashes arrived.
        let configuration = ReconcilerConfiguration(maxPathsPerRequest: 16)
        let rig = try await rig(server: sampleRecords(100), configuration: configuration)
        await rig.source.expireNodeHashes(times: 1, afterCalls: 2)
        let report = try await rig.reconciler.reconcile()
        XCTAssertEqual(report.restarts, 1)
        XCTAssertEqual(report.outcome, .converged)
        let hashes = await rig.source.hashesReturned
        let buckets = await rig.source.bucketsReturned
        let entries = await rig.source.entriesReturned
        XCTAssertEqual(report.nodeHashesReceived, hashes, "includes the hashes of the expired attempt")
        let atExpiry = await rig.source.hashesReturnedAtExpiry
        XCTAssertEqual(atExpiry, 32, "the expired attempt received 16 level-1 hashes and one 16-path chunk")
        XCTAssertEqual(report.bucketsListed, buckets)
        XCTAssertEqual(report.entriesReceived, entries)
        let metadata = await rig.source.metadataBytesReturned
        XCTAssertEqual(report.metadataBytes, metadata)
    }

    func testCountsIncludeListingsReceivedBeforeARestart() async throws {
        // 98 differing buckets, listed 16 per request (7 requests per attempt); the second
        // listing request expires after the first chunk's listings arrived.
        let configuration = ReconcilerConfiguration(maxPathsPerRequest: 16)
        let rig = try await rig(server: sampleRecords(100), configuration: configuration)
        await rig.source.expireBucketEntries(times: 1, afterCalls: 1)
        let report = try await rig.reconciler.reconcile()
        XCTAssertEqual(report.restarts, 1)
        XCTAssertEqual(report.outcome, .converged)
        let buckets = await rig.source.bucketsReturned
        let entries = await rig.source.entriesReturned
        let metadata = await rig.source.metadataBytesReturned
        let bucketCalls = await rig.source.bucketCalls
        XCTAssertGreaterThan(bucketCalls, 3, "the listing took several requests in each attempt")
        XCTAssertEqual(report.bucketsListed, buckets, "includes the first attempt's listings")
        XCTAssertEqual(report.entriesReceived, entries)
        XCTAssertEqual(report.metadataBytes, metadata)
    }

    func testTheBudgetCoversRestartsInThePayloadPhase() async throws {
        let records = sampleRecords(100)
        let configuration = ReconcilerConfiguration(maxRecordsPerRequest: 2, maxRecordsPerPass: 6)
        let rig = try await rig(server: records, local: records, configuration: configuration)
        var changes: [RecordKey: Data?] = [:]
        for index in 0..<10 { changes[RecordKey("doc-\(index)")] = data("v2 \(index)") }
        await rig.server.write(changes)
        // The second payload request expires: 2 records were already applied.
        await rig.source.expirePayloads(times: 1)
        let report = try await rig.reconciler.reconcile()
        XCTAssertEqual(report.restarts, 1)
        XCTAssertEqual(report.recordsFetched, 6, "the budget holds across the restart")
        XCTAssertEqual(report.outcome, .partial(remainingUpserts: 4))
    }

    func testAPassThatChangedThingsBeforeARestartReportsConverged() async throws {
        let records = sampleRecords(50)
        let rig = try await rig(server: records, local: records, configuration: ReconcilerConfiguration(maxRecordsPerRequest: 2))
        var changes: [RecordKey: Data?] = [:]
        for index in 0..<4 { changes[RecordKey("doc-\(index)")] = data("v2 \(index)") }
        await rig.server.write(changes)
        // The second payload request expires, and meanwhile the server reverts doc-2 and doc-3,
        // so after the restart the server equals what the replica already holds.
        let server = rig.server
        let revert: [RecordKey: Data?] = [RecordKey("doc-2"): records[RecordKey("doc-2")], RecordKey("doc-3"): records[RecordKey("doc-3")]]
        await rig.source.expirePayloads(times: 1) { await server.write(revert) }
        let report = try await rig.reconciler.reconcile()
        XCTAssertEqual(report.restarts, 1)
        XCTAssertEqual(report.recordsFetched, 2)
        XCTAssertEqual(report.outcome, .converged, "not .alreadyInSync: this pass applied doc-0 and doc-1")
    }

    func testAPassThatOnlyDeletedBeforeARestartReportsConverged() async throws {
        let records = sampleRecords(50)
        let rig = try await rig(server: records, local: records)
        let change: [RecordKey: Data?] = [RecordKey("doc-0"): nil, RecordKey("doc-1"): data("v2 1")]
        await rig.server.write(change)
        // The deletes land, then the first payload request expires while the server reverts
        // doc-1, so after the restart the roots are equal and nothing was fetched.
        let server = rig.server
        let revert: [RecordKey: Data?] = [RecordKey("doc-1"): records[RecordKey("doc-1")]]
        await rig.source.expirePayloads(times: 1, afterCalls: 0) { await server.write(revert) }
        let report = try await rig.reconciler.reconcile()
        XCTAssertEqual(report.restarts, 1)
        XCTAssertEqual(report.recordsDeleted, 1)
        XCTAssertEqual(report.recordsFetched, 0)
        XCTAssertEqual(report.outcome, .converged, "not .alreadyInSync: this pass deleted doc-0")
    }

    func testOtherTreeShapesConverge() async throws {
        for (bits, depth) in [(1, 1), (8, 2), (1, 16), (2, 3)] {
            let shape = try TreeShape(fanoutBits: bits, depth: depth)
            let records = sampleRecords(150)
            let rig = try await rig(server: records, shape: shape)
            let first = try await rig.reconciler.reconcile()
            XCTAssertEqual(first.outcome, .converged, "\(shape)")
            let change: [RecordKey: Data?] = [RecordKey("doc-7"): data("edited"), RecordKey("doc-8"): nil]
            await rig.server.write(change)
            let second = try await rig.reconciler.reconcile()
            XCTAssertEqual(second.outcome, .converged, "\(shape)")
            XCTAssertEqual(second.recordsFetched, 1, "\(shape)")
            XCTAssertEqual(second.recordsDeleted, 1, "\(shape)")
            let stored = await rig.store.payloads
            let serverPayloads = await rig.server.currentPayloads
            XCTAssertEqual(stored, serverPayloads, "\(shape)")
        }
    }

    func testAnEmptyWriteIsNotANewSnapshot() async throws {
        let server = InMemoryReplicaSource(payloads: sampleRecords(5), retainedSnapshots: 1)
        let before = await server.openSnapshot()
        await server.write([:])
        let after = await server.openSnapshot()
        XCTAssertEqual(before, after)
        let hashes = try await server.nodeHashes([.root], in: before)
        XCTAssertEqual(hashes.count, 1, "the pinned snapshot is still served")
    }

    func testAWriteThatChangesNothingKeepsTheSnapshotID() async throws {
        let records = sampleRecords(5)
        let server = InMemoryReplicaSource(payloads: records, retainedSnapshots: 1)
        let before = await server.openSnapshot()
        let same: [RecordKey: Data?] = [RecordKey("doc-1"): records[RecordKey("doc-1")], RecordKey("absent"): nil]
        await server.write(same)
        let after = await server.openSnapshot()
        XCTAssertEqual(after, before, "same bytes again and deleting an absent key change nothing")
        await server.write([RecordKey("doc-1"): data("changed")])
        let changed = await server.openSnapshot()
        XCTAssertEqual(changed.id, before.id + 1)
    }

    func testBudgetEqualToTheWorkConvergesInOnePass() async throws {
        let records = sampleRecords(100)
        let rig = try await rig(server: records, local: records, configuration: ReconcilerConfiguration(maxRecordsPerPass: 4))
        var changes: [RecordKey: Data?] = [:]
        for index in 0..<4 { changes[RecordKey("doc-\(index)")] = data("v2 \(index)") }
        await rig.server.write(changes)
        let report = try await rig.reconciler.reconcile()
        XCTAssertEqual(report.outcome, .converged)
        XCTAssertEqual(report.recordsFetched, 4)
    }

    func testBudgetOneBelowTheWorkLeavesOne() async throws {
        let records = sampleRecords(100)
        let rig = try await rig(server: records, local: records, configuration: ReconcilerConfiguration(maxRecordsPerPass: 3))
        var changes: [RecordKey: Data?] = [:]
        for index in 0..<4 { changes[RecordKey("doc-\(index)")] = data("v2 \(index)") }
        await rig.server.write(changes)
        let report = try await rig.reconciler.reconcile()
        XCTAssertEqual(report.outcome, .partial(remainingUpserts: 1))
    }

    func testBatchesFollowMaxRecordsPerRequest() async throws {
        let rig = try await rig(server: sampleRecords(10), configuration: ReconcilerConfiguration(maxRecordsPerRequest: 4))
        _ = try await rig.reconciler.reconcile()
        let payloadCalls = await rig.source.payloadCalls
        XCTAssertEqual(payloadCalls, 3, "10 records in batches of 4")
    }

    // MARK: Snapshots

    func testAnExpiredSnapshotRestartsThePass() async throws {
        let rig = try await rig(server: sampleRecords(100))
        await rig.source.expireNodeHashes(times: 1)
        let report = try await rig.reconciler.reconcile()
        XCTAssertEqual(report.outcome, .converged)
        XCTAssertEqual(report.restarts, 1)
        let opens = await rig.source.openCalls
        XCTAssertEqual(opens, 2)
        // snapshot + failed level-1 request, then snapshot, levels 1 and 2 (1 request each),
        // level 3 (2 requests: more than 1,024 paths), 1 listing and 2 payload batches (100
        // records, 64 per batch). The failed request counts too.
        XCTAssertEqual(report.roundTrips, 10)
        let sent = await rig.source.openCalls + rig.source.nodeHashCalls + rig.source.bucketCalls + rig.source.payloadCalls
        XCTAssertEqual(report.roundTrips, sent)
    }

    func testWithOneRetainedSnapshotAWriteExpiresTheOldOne() async throws {
        // Retaining one snapshot means the server's next write expires the pinned one.
        let rig = try await rig(server: sampleRecords(100), retainedSnapshots: 1)
        let server = rig.server
        let firstOpen = try await rig.source.openSnapshot()
        await server.write([RecordKey("late"): data("arrived mid-pass")])
        do {
            _ = try await server.nodeHashes([.root], in: firstOpen)
            XCTFail("the old snapshot should have expired")
        } catch {
            XCTAssertEqual(error as? ReplicaSourceError, .snapshotExpired)
        }
    }

    func testSnapshotChurnGivesUpAfterMaxRestarts() async throws {
        let rig = try await rig(server: sampleRecords(10), configuration: ReconcilerConfiguration(maxRestarts: 2))
        await rig.source.expireForever()
        do {
            _ = try await rig.reconciler.reconcile()
            XCTFail("expected snapshotChurn")
        } catch {
            XCTAssertEqual(error as? ReconcileError, .snapshotChurn(restarts: 2))
        }
        let opens = await rig.source.openCalls
        XCTAssertEqual(opens, 3, "the first attempt plus 2 restarts")
    }

    func testZeroRestartsFailsOnTheFirstExpiry() async throws {
        let rig = try await rig(server: sampleRecords(10), configuration: ReconcilerConfiguration(maxRestarts: 0))
        await rig.source.expireNodeHashes(times: 1)
        do {
            _ = try await rig.reconciler.reconcile()
            XCTFail("expected snapshotChurn")
        } catch {
            XCTAssertEqual(error as? ReconcileError, .snapshotChurn(restarts: 0))
        }
    }

    func testRestartsExactlyAtTheLimitSucceed() async throws {
        let rig = try await rig(server: sampleRecords(10), configuration: ReconcilerConfiguration(maxRestarts: 2))
        await rig.source.expireNodeHashes(times: 2)
        let report = try await rig.reconciler.reconcile()
        XCTAssertEqual(report.outcome, .converged)
        XCTAssertEqual(report.restarts, 2)
    }

    func testAShapeMismatchIsRefused() async throws {
        let rig = try await rig(server: sampleRecords(10))
        let other = try TreeShape(fanoutBits: 2, depth: 2)
        await rig.source.reportShape(other)
        do {
            _ = try await rig.reconciler.reconcile()
            XCTFail("expected shapeMismatch")
        } catch {
            XCTAssertEqual(error as? ReconcileError, .shapeMismatch(local: .standard, remote: other))
        }
    }

    // MARK: A lying or broken server

    func testATamperedPayloadIsRefusedAndItsBatchIsNotApplied() async throws {
        let records = sampleRecords(100)
        let rig = try await rig(server: records, local: records, configuration: ReconcilerConfiguration(maxRecordsPerRequest: 2))
        var changes: [RecordKey: Data?] = [:]
        for index in 0..<4 { changes[RecordKey("doc-\(index)")] = data("v2 \(index)") }
        await rig.server.write(changes)
        // Flip one byte of one payload in the second batch.
        await rig.source.rewritePayloads { batch, answer in
            guard batch == 2, let key = answer.keys.sorted().first, var bytes = answer[key] else { return answer }
            bytes[bytes.startIndex] ^= 0x01
            var changed = answer
            changed[key] = bytes
            return changed
        }
        do {
            _ = try await rig.reconciler.reconcile()
            XCTFail("expected integrityFailure")
        } catch {
            XCTAssertEqual(error as? ReconcileError, .integrityFailure(RecordKey("doc-2")))
        }
        // Keys in byte order: doc-0, doc-1 (batch 1, applied), doc-2, doc-3 (batch 2, refused).
        let stored = await rig.store.payloads
        XCTAssertEqual(stored[RecordKey("doc-0")], data("v2 0"))
        XCTAssertEqual(stored[RecordKey("doc-1")], data("v2 1"))
        XCTAssertEqual(stored[RecordKey("doc-2")], records[RecordKey("doc-2")])
        XCTAssertEqual(stored[RecordKey("doc-3")], records[RecordKey("doc-3")])
        // The next clean pass repairs the rest.
        await rig.source.rewritePayloads { _, answer in answer }
        let report = try await rig.reconciler.reconcile()
        XCTAssertEqual(report.outcome, .converged)
        XCTAssertEqual(report.recordsFetched, 2)
    }

    func testANodeHashThatDoesNotMatchItsParentIsRefused() async throws {
        let rig = try await rig(server: sampleRecords(100))
        let fake = Digest.of(data("forged"))
        await rig.source.rewriteNodes { level, answer in
            guard level == 2, let path = answer.keys.sorted().first else { return answer }
            var forged = answer
            forged[path] = fake
            return forged
        }
        do {
            _ = try await rig.reconciler.reconcile()
            XCTFail("expected a protocol violation")
        } catch {
            guard case .protocolViolation(.childrenDoNotMatchParent(let parent)) = error as? ReconcileError else {
                return XCTFail("expected childrenDoNotMatchParent, got \(error)")
            }
            XCTAssertEqual(parent.level, 1)
        }
        let stored = await rig.store.payloads
        XCTAssertTrue(stored.isEmpty, "nothing is applied before the tree checks out")
    }

    func testAForgedRootLevelIsRefused() async throws {
        let rig = try await rig(server: sampleRecords(100))
        await rig.source.rewriteNodes { level, answer in
            guard level == 1 else { return answer }
            return answer.mapValues { _ in MerkleTree.emptyBucketHash }
        }
        do {
            _ = try await rig.reconciler.reconcile()
            XCTFail("expected a protocol violation")
        } catch {
            XCTAssertEqual(error as? ReconcileError, .protocolViolation(.childrenDoNotMatchParent(.root)))
        }
    }

    func testAMissingNodeHashIsRefused() async throws {
        let rig = try await rig(server: sampleRecords(100))
        await rig.source.rewriteNodes { level, answer in
            guard level == 1, let path = answer.keys.sorted().last else { return answer }
            var short = answer
            short[path] = nil
            return short
        }
        do {
            _ = try await rig.reconciler.reconcile()
            XCTFail("expected a protocol violation")
        } catch {
            XCTAssertEqual(error as? ReconcileError, .protocolViolation(.nodeHashesDoNotMatchRequest(level: 1)))
        }
    }

    func testAnExtraNodeHashIsRefused() async throws {
        let rig = try await rig(server: sampleRecords(100))
        await rig.source.rewriteNodes { level, answer in
            guard level == 1 else { return answer }
            var padded = answer
            padded[NodePath(level: 1, index: 99)] = MerkleTree.emptyBucketHash
            return padded
        }
        do {
            _ = try await rig.reconciler.reconcile()
            XCTFail("expected a protocol violation")
        } catch {
            XCTAssertEqual(error as? ReconcileError, .protocolViolation(.nodeHashesDoNotMatchRequest(level: 1)))
        }
    }

    func testABucketListingWithADroppedEntryIsRefused() async throws {
        let rig = try await rig(server: sampleRecords(100))
        await rig.source.rewriteBuckets { answer in
            var changed = answer
            for (bucket, entries) in answer where !entries.isEmpty {
                var fewer = entries
                if let key = entries.keys.sorted().first { fewer[key] = nil }
                changed[bucket] = fewer
                break
            }
            return changed
        }
        do {
            _ = try await rig.reconciler.reconcile()
            XCTFail("expected a protocol violation")
        } catch {
            guard case .protocolViolation(.bucketDoesNotMatchHash) = error as? ReconcileError else {
                return XCTFail("expected bucketDoesNotMatchHash, got \(error)")
            }
        }
        let stored = await rig.store.payloads
        XCTAssertTrue(stored.isEmpty)
    }

    func testAKeyListedInTheWrongBucketIsRefused() async throws {
        let rig = try await rig(server: sampleRecords(100))
        let intruder = RecordKey("intruder")
        let home = TreeShape.standard.bucket(for: intruder)
        await rig.source.rewriteBuckets { answer in
            var changed = answer
            for (bucket, entries) in answer where bucket != home {
                var more = entries
                more[intruder] = Digest.of(data("x"))
                changed[bucket] = more
                break
            }
            return changed
        }
        do {
            _ = try await rig.reconciler.reconcile()
            XCTFail("expected a protocol violation")
        } catch {
            XCTAssertEqual(error as? ReconcileError, .protocolViolation(.keyInWrongBucket(intruder)))
        }
    }

    func testAnUnrequestedBucketIsRefused() async throws {
        let rig = try await rig(server: sampleRecords(100))
        await rig.source.rewriteBuckets { answer in
            var padded = answer
            let spare = (0..<TreeShape.standard.bucketCount).first { answer[$0] == nil } ?? 0
            padded[spare] = [:]
            return padded
        }
        do {
            _ = try await rig.reconciler.reconcile()
            XCTFail("expected a protocol violation")
        } catch {
            XCTAssertEqual(error as? ReconcileError, .protocolViolation(.bucketListingDoesNotMatchRequest))
        }
    }

    func testAMissingBucketIsRefused() async throws {
        let rig = try await rig(server: sampleRecords(100))
        await rig.source.rewriteBuckets { answer in
            var short = answer
            if let bucket = answer.keys.sorted().first { short[bucket] = nil }
            return short
        }
        do {
            _ = try await rig.reconciler.reconcile()
            XCTFail("expected a protocol violation")
        } catch {
            XCTAssertEqual(error as? ReconcileError, .protocolViolation(.bucketListingDoesNotMatchRequest))
        }
    }

    func testAMissingPayloadIsRefused() async throws {
        let rig = try await rig(server: sampleRecords(10))
        await rig.source.rewritePayloads { _, answer in
            var short = answer
            if let key = answer.keys.sorted().first { short[key] = nil }
            return short
        }
        do {
            _ = try await rig.reconciler.reconcile()
            XCTFail("expected a protocol violation")
        } catch {
            XCTAssertEqual(error as? ReconcileError, .protocolViolation(.payloadsDoNotMatchRequest))
        }
    }

    func testAnUnrequestedPayloadIsRefused() async throws {
        let rig = try await rig(server: sampleRecords(10), configuration: ReconcilerConfiguration(maxRecordsPerRequest: 2))
        await rig.source.rewritePayloads { _, answer in
            var padded = answer
            padded[RecordKey("not-asked-for")] = data("x")
            return padded
        }
        do {
            _ = try await rig.reconciler.reconcile()
            XCTFail("expected a protocol violation")
        } catch {
            XCTAssertEqual(error as? ReconcileError, .protocolViolation(.payloadsDoNotMatchRequest))
        }
    }

    func testAPayloadUnderASwappedKeyIsRefused() async throws {
        // Same number of payloads as requested, but one is filed under a key nobody asked for.
        let rig = try await rig(server: sampleRecords(10), configuration: ReconcilerConfiguration(maxRecordsPerRequest: 2))
        await rig.source.rewritePayloads { _, answer in
            guard let key = answer.keys.sorted().first, let bytes = answer[key] else { return answer }
            var swapped = answer
            swapped[key] = nil
            swapped[RecordKey("not-asked-for")] = bytes
            return swapped
        }
        do {
            _ = try await rig.reconciler.reconcile()
            XCTFail("expected a protocol violation")
        } catch {
            XCTAssertEqual(error as? ReconcileError, .protocolViolation(.payloadsDoNotMatchRequest))
        }
    }

    // MARK: The store

    func testAFailedStoreWriteLeavesTheTreeUnchangedAndTheNextPassRecovers() async throws {
        let rig = try await rig(server: sampleRecords(20))
        let before = await rig.reconciler.localRoot
        await rig.store.failNextApply()
        do {
            _ = try await rig.reconciler.reconcile()
            XCTFail("expected the store's error")
        } catch {
            XCTAssertTrue(error is FlakyStore.Failure)
        }
        let after = await rig.reconciler.localRoot
        XCTAssertEqual(after, before)
        let report = try await rig.reconciler.reconcile()
        XCTAssertEqual(report.outcome, .converged)
        XCTAssertEqual(report.recordsFetched, 20)
    }

    func testAStoreThatDropsWritesIsRepairedAfterReopening() async throws {
        // A broken store acknowledges upserts it never made. The running reconciler cannot see
        // that; a reconciler opened on the same store rebuilds its tree from what the store
        // really holds, so the next pass finds and repairs the gap.
        let records = sampleRecords(30)
        let server = InMemoryReplicaSource(payloads: records)
        let store = FlakyStore()
        await store.setDropUpserts(true)
        let first = try await Reconciler(store: store, source: server)
        let report = try await first.reconcile()
        XCTAssertEqual(report.outcome, .converged, "the running reconciler trusts the store's answer")
        let afterBrokenPass = await store.payloads
        XCTAssertTrue(afterBrokenPass.isEmpty)

        await store.setDropUpserts(false)
        let reopened = try await Reconciler(store: store, source: server)
        let repair = try await reopened.reconcile()
        XCTAssertEqual(repair.outcome, .converged)
        XCTAssertEqual(repair.recordsFetched, 30)
        let stored = await store.payloads
        XCTAssertEqual(stored, records)
    }

    // MARK: Concurrency

    func testACallDuringAPassJoinsItInsteadOfStartingAnother() async throws {
        let rig = try await rig(server: sampleRecords(50))
        await rig.source.closeGate()
        let first = startReconcile(rig.reconciler)
        let source = rig.source
        let opened = await finishes(within: 5) { await source.waitUntilOpened() }
        XCTAssertTrue(opened, "the first pass should reach openSnapshot")
        let second = startReconcile(rig.reconciler)
        let reconciler = rig.reconciler
        let joined = await finishes(within: 5) {
            while await reconciler.joinedCalls < 1 { await Task.yield() }
        }
        XCTAssertTrue(joined, "the second call should join the running pass")
        await rig.source.openGate()
        let one = try await first.value
        let two = try await second.value
        XCTAssertEqual(one, two)
        XCTAssertEqual(one.outcome, .converged)
        let opens = await rig.source.openCalls
        XCTAssertEqual(opens, 1, "only one pass ran")
    }

    func testCancellingTheCallerDoesNotCancelThePass() async throws {
        let records = sampleRecords(40)
        let rig = try await rig(server: records)
        await rig.source.closeGate()
        let caller = startReconcile(rig.reconciler)
        let source = rig.source
        let opened = await finishes(within: 5) { await source.waitUntilOpened() }
        XCTAssertTrue(opened)
        caller.cancel()
        await rig.source.openGate()
        let report = try await caller.value
        XCTAssertEqual(report.outcome, .converged, "the shared pass ran to the end")
        let stored = await rig.store.payloads
        XCTAssertEqual(stored, records)
    }

    func testAJoinedCallerGetsTheSharedPassError() async throws {
        let rig = try await rig(server: sampleRecords(10), configuration: ReconcilerConfiguration(maxRestarts: 0))
        await rig.source.expireForever()
        await rig.source.closeGate()
        let first = startReconcile(rig.reconciler)
        let source = rig.source
        let opened = await finishes(within: 5) { await source.waitUntilOpened() }
        XCTAssertTrue(opened)
        let second = startReconcile(rig.reconciler)
        let reconciler = rig.reconciler
        let joined = await finishes(within: 5) {
            while await reconciler.joinedCalls < 1 { await Task.yield() }
        }
        XCTAssertTrue(joined)
        await rig.source.openGate()
        for task in [first, second] {
            do {
                _ = try await task.value
                XCTFail("expected snapshotChurn")
            } catch {
                XCTAssertEqual(error as? ReconcileError, .snapshotChurn(restarts: 0))
            }
        }
        let opens = await rig.source.openCalls
        XCTAssertEqual(opens, 1)
    }

    func testRetainedSnapshotsIsAtLeastOne() async throws {
        let server = InMemoryReplicaSource(payloads: sampleRecords(5), retainedSnapshots: 0)
        let retained = await server.retainedSnapshots
        XCTAssertEqual(retained, 1)
        await server.write([RecordKey("new"): data("x")])
        let handle = await server.openSnapshot()
        let hashes = try await server.nodeHashes([NodePath(level: 1, index: 0)], in: handle)
        XCTAssertEqual(hashes.count, 1, "the newest snapshot is always kept")
    }

    func testTheReferenceServerIgnoresBucketsOutOfRange() async throws {
        let server = InMemoryReplicaSource(payloads: sampleRecords(5))
        let handle = await server.openSnapshot()
        let answer = try await server.bucketEntries([-1, 4_096, 0], in: handle)
        XCTAssertEqual(Set(answer.keys), [0])
    }

    func testReportMemberwiseInit() {
        let report = ReconcileReport(outcome: .converged, snapshotID: 7, roundTrips: 6, nodeHashesReceived: 1,
                                     bucketsListed: 2, entriesReceived: 3, recordsFetched: 4, payloadBytes: 5,
                                     metadataBytes: 8, recordsDeleted: 9, restarts: 10)
        XCTAssertEqual(report.outcome, .converged)
        XCTAssertEqual(report.snapshotID, 7)
        XCTAssertEqual(report.roundTrips, 6)
        XCTAssertEqual(report.nodeHashesReceived, 1)
        XCTAssertEqual(report.bucketsListed, 2)
        XCTAssertEqual(report.entriesReceived, 3)
        XCTAssertEqual(report.recordsFetched, 4)
        XCTAssertEqual(report.payloadBytes, 5)
        XCTAssertEqual(report.metadataBytes, 8)
        XCTAssertEqual(report.recordsDeleted, 9)
        XCTAssertEqual(report.restarts, 10)
        XCTAssertEqual(ReconcileReport().outcome, .alreadyInSync)
        XCTAssertEqual(ReconcileReport().roundTrips, 0)
    }

    func testACallAfterAPassFinishesStartsANewPass() async throws {
        let rig = try await rig(server: sampleRecords(10))
        let first = try await rig.reconciler.reconcile()
        XCTAssertEqual(first.outcome, .converged)
        let second = try await rig.reconciler.reconcile()
        XCTAssertEqual(second.outcome, .alreadyInSync)
        let opens = await rig.source.openCalls
        XCTAssertEqual(opens, 2)
        let joined = await rig.reconciler.joinedCalls
        XCTAssertEqual(joined, 0)
    }
}
