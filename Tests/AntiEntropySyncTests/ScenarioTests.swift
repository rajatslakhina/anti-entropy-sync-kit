@testable import AntiEntropySync
@testable import AntiEntropySyncUI
import Foundation
import XCTest

/// Pins every number the demo screen and the READMEs quote for the default corpus.
@MainActor
final class ScenarioTests: XCTestCase {
    private func model() -> ReplicaConsoleModel {
        ReplicaConsoleModel(corpus: SampleCorpus(articles: 400, chunksPerArticle: 10, seed: 2026))
    }

    func testFirstSyncDownloadsTheWholeCorpus() async throws {
        let model = model()
        await model.run(.firstSync)
        let report = try XCTUnwrap(model.lastReport)
        XCTAssertEqual(report.outcome, .converged)
        XCTAssertEqual(report.recordsFetched, 4_000)
        XCTAssertEqual(model.replicaCount, 4_000)
        // When everything differs the walk is pure overhead: 2.6 MB against 2.3 MB of payloads.
        XCTAssertEqual(report.payloadBytes, 2_278_558)
        XCTAssertEqual(model.serverPayloadBytes, 2_278_558)
        XCTAssertEqual(ReplicaConsoleModel.formatBytes(ReplicaConsoleModel.totalBytes(report)), "2.6 MB")
        XCTAssertEqual(ReplicaConsoleModel.formatBytes(model.serverPayloadBytes), "2.3 MB")
        XCTAssertEqual(report.roundTrips, 73)
        XCTAssertEqual(model.replicaRoot, model.serverRoot)
        XCTAssertFalse(model.cells.contains(.differs))
        XCTAssertEqual(model.passes.count, 1, "first sync stops after one pass")
        XCTAssertEqual(model.serverCount, 4_000, "and makes no server change")
    }

    func testReembedFetchesOnlyTheChangedChunks() async throws {
        let model = model()
        await model.run(.reembed)
        let report = try XCTUnwrap(model.lastReport)
        XCTAssertEqual(report.outcome, .converged)
        XCTAssertEqual(report.recordsFetched, 13, "10 re-embedded chunks and 3 new ones")
        XCTAssertEqual(report.recordsDeleted, 2)
        XCTAssertEqual(report.roundTrips, 6)
        XCTAssertEqual(model.serverCount, 4_001)
        XCTAssertEqual(model.replicaRoot, model.serverRoot)
        // The figures the READMEs quote.
        XCTAssertEqual(report.payloadBytes, 7_485)
        XCTAssertEqual(report.metadataBytes, 13_688)
        XCTAssertEqual(report.nodeHashesReceived, 384)
        XCTAssertEqual(report.bucketsListed, 15)
        XCTAssertEqual(report.entriesReceived, 25)
        XCTAssertEqual(model.serverRoot?.description, "4823ee25", "the root the screenshot shows")
        XCTAssertEqual(model.passes.map(\.text), ["Pass 1: converged · 73 requests · 4,000 fetched",
                                                 "Pass 2: converged · 6 requests · 13 fetched · 2 deleted"])
        XCTAssertEqual(ReplicaConsoleModel.formatBytes(ReplicaConsoleModel.totalBytes(report)), "21.2 KB")
        XCTAssertEqual(model.serverPayloadBytes, 2_279_222)
        XCTAssertEqual(ReplicaConsoleModel.formatBytes(model.serverPayloadBytes), "2.3 MB")
        XCTAssertEqual(model.cells.filter { $0 == .repaired }.count, 14, "the README's screenshot caption")
        XCTAssertFalse(model.cells.contains(.differs))
        XCTAssertEqual(model.passes.count, 2)
    }

    func testTamperedPayloadIsRefused() async throws {
        let model = model()
        await model.run(.tamper)
        XCTAssertEqual(model.lastError, .integrityFailure(SampleCorpus.key(article: 7, chunk: 10)),
                       "the key the README and the screenshot quote")
        XCTAssertNil(model.lastReport, "a refused pass shows no report, not the previous pass's")
        XCTAssertNotEqual(model.replicaRoot, model.serverRoot)
        XCTAssertEqual(model.cells.filter { $0 == .differs }.count, 13, "the README's screenshot caption")
        XCTAssertEqual(model.cells.filter { $0 == .repaired }.count, 1, "the 2 deletes, applied before the refused batch")
        // The deletes were applied (they came from verified listings); no upsert was.
        XCTAssertEqual(model.replicaCount, 3_998)
        XCTAssertEqual(model.replicaRoot?.description, "e7656613")
        XCTAssertEqual(model.serverRoot?.description, "4823ee25")
        XCTAssertEqual(model.passes.last?.failed, true)
        // A clean pass afterwards converges.
        await model.sync()
        XCTAssertEqual(model.lastReport?.outcome, .converged)
        XCTAssertNil(model.lastError)
        XCTAssertEqual(model.replicaRoot, model.serverRoot)
    }

    func testChurnRestartsOnceAndConverges() async throws {
        let model = model()
        await model.run(.churn)
        let report = try XCTUnwrap(model.lastReport)
        XCTAssertEqual(report.outcome, .converged)
        XCTAssertEqual(report.restarts, 1)
        XCTAssertEqual(report.roundTrips, 8, "snapshot, the failed level-1 request, then 6 on the new snapshot")
        XCTAssertEqual(report.recordsFetched, 14, "13 from the change plus the write that arrived mid-pass")
        XCTAssertEqual(report.recordsDeleted, 2)
        XCTAssertEqual(model.cells.filter { $0 == .repaired }.count, 14)
        XCTAssertEqual(report.nodeHashesReceived, 400)
        XCTAssertEqual(report.bucketsListed, 16)
        XCTAssertEqual(report.entriesReceived, 27)
        XCTAssertEqual(ReplicaConsoleModel.formatBytes(ReplicaConsoleModel.totalBytes(report)), "22.4 KB")
        XCTAssertEqual(model.serverRoot?.description, "f39604c5")
        XCTAssertEqual(model.passes.last?.text, "Pass 2: converged · 8 requests · 14 fetched · 2 deleted · 1 restart")
        XCTAssertEqual(model.replicaRoot, model.serverRoot)
    }

    func testTwoBudgetPassesLeaveThreeAndSyncFinishes() async throws {
        let model = model()
        await model.run(.budget)
        XCTAssertEqual(model.passes.count, 3)
        XCTAssertEqual(model.passes.dropFirst().first?.text.hasPrefix("Pass 2: partial, 8 left"), true)
        XCTAssertEqual(model.lastReport?.outcome, .partial(remainingUpserts: 3))
        XCTAssertEqual(model.lastReport?.roundTrips, 6)
        XCTAssertEqual(model.lastReport?.recordsFetched, 5)
        XCTAssertEqual(model.lastReport?.nodeHashesReceived, 272)
        XCTAssertEqual(model.lastReport?.bucketsListed, 8)
        XCTAssertEqual(model.lastReport?.entriesReceived, 15)
        XCTAssertEqual(model.lastReport.map { ReplicaConsoleModel.formatBytes(ReplicaConsoleModel.totalBytes($0)) }, "12.4 KB")
        XCTAssertEqual(model.lastReport?.metadataBytes, 9_544, "most of a partial pass's bytes are the walk, not the budget")
        XCTAssertEqual(model.replicaRoot?.description, "f2b1c1dd")
        XCTAssertEqual(model.passes.last?.text, "Pass 3: partial, 3 left · 6 requests · 5 fetched")
        XCTAssertEqual(model.cells.filter { $0 == .differs }.count, 3, "the README's screenshot caption")
        XCTAssertEqual(model.cells.filter { $0 == .repaired }.count, 11, "the README's screenshot caption")
        // The Sync button: the app's normal budget.
        await model.sync()
        XCTAssertEqual(model.lastReport?.outcome, .converged)
        XCTAssertEqual(model.replicaRoot, model.serverRoot)
    }

    func testChangeServerThenSync() async throws {
        let model = model()
        await model.run(.firstSync)
        await model.changeServer()
        XCTAssertTrue(model.cells.contains(.differs))
        let afterFirstTap = model.serverRoot
        await model.changeServer()
        XCTAssertNotEqual(model.serverRoot, afterFirstTap, "a second tap without a Sync still changes the server")
        await model.sync()
        XCTAssertEqual(model.lastReport?.outcome, .converged)
        XCTAssertFalse(model.cells.contains(.differs))
    }

    func testCorpusIsDeterministic() {
        let corpus = SampleCorpus()
        XCTAssertEqual(corpus.payload(article: 3, chunk: 4, model: "embed-v1"), corpus.payload(article: 3, chunk: 4, model: "embed-v1"))
        XCTAssertEqual(SampleCorpus().payloads(), SampleCorpus().payloads())
        XCTAssertNotEqual(corpus.payload(article: 3, chunk: 4, model: "embed-v1"), corpus.payload(article: 3, chunk: 4, model: "embed-v2"))
        XCTAssertNotEqual(corpus.payload(article: 3, chunk: 4, model: "embed-v1"), corpus.payload(article: 3, chunk: 4, model: "embed-v1", revision: 1))
        XCTAssertNotEqual(SampleCorpus(seed: 1).payloads(), SampleCorpus(seed: 2).payloads())
        XCTAssertEqual(corpus.recordCount, 4_000)
    }

    func testDifferentModelsGiveDifferentVectors() throws {
        func vector(_ model: String) throws -> Substring {
            let text = String(decoding: SampleCorpus().payload(article: 3, chunk: 4, model: model), as: UTF8.self)
            let start = try XCTUnwrap(text.range(of: "vector="))
            return text[start.upperBound...]
        }
        XCTAssertNotEqual(try vector("embed-v1"), try vector("embed-v2"), "same-length model names must still differ")
        XCTAssertEqual(try vector("embed-v1"), try vector("embed-v1"))
    }

    func testCorpusSizeIsClamped() {
        XCTAssertEqual(SampleCorpus(articles: 0, chunksPerArticle: -3).recordCount, 1)
        XCTAssertEqual(SampleCorpus(articles: Int.max, chunksPerArticle: Int.max).recordCount, 10_000)
        XCTAssertEqual(SampleCorpus(articles: 1_000, chunksPerArticle: 10).recordCount, 10_000)
        XCTAssertEqual(SampleCorpus(articles: 1_001, chunksPerArticle: 11).articles, 1_000)
        XCTAssertEqual(SampleCorpus(articles: 1_001, chunksPerArticle: 11).chunksPerArticle, 10)
        XCTAssertEqual(SampleCorpus(articles: 5, chunksPerArticle: 0).chunksPerArticle, 1)
        XCTAssertEqual(SampleCorpus(articles: 0, chunksPerArticle: 5).articles, 1)
    }

    func testCallsWhileBusyDoNothing() async throws {
        let model = model()
        let running = Task { await model.run(.reembed) }
        let busy = await finishes(within: 10) { @MainActor in
            while !model.isBusy { await Task.yield() }
        }
        XCTAssertTrue(busy)
        await model.sync()
        await model.changeServer()
        await model.run(.firstSync)
        await running.value
        XCTAssertEqual(model.currentScenario, .reembed, "run was ignored while busy")
        XCTAssertEqual(model.passes.count, 2, "sync was ignored while busy")
        XCTAssertEqual(model.serverCount, 4_001)
        XCTAssertEqual(model.replicaRoot, model.serverRoot, "changeServer was ignored while busy")
    }

    func testCountFormatting() {
        XCTAssertEqual(ReplicaConsoleModel.count(4_000), "4,000")
        XCTAssertEqual(ReplicaConsoleModel.count(13), "13")
    }

    func testTotalBytesSaturates() {
        let report = ReconcileReport(outcome: .converged, snapshotID: 1, roundTrips: 1, nodeHashesReceived: 0,
                                     bucketsListed: 0, entriesReceived: 0, recordsFetched: 0, payloadBytes: Int.max,
                                     metadataBytes: 1, recordsDeleted: 0, restarts: 0)
        XCTAssertEqual(ReplicaConsoleModel.totalBytes(report), Int.max)
    }

    func testFormatBytes() {
        XCTAssertEqual(ReplicaConsoleModel.formatBytes(999), "999 B")
        XCTAssertEqual(ReplicaConsoleModel.formatBytes(999_949), "999.9 KB")
        XCTAssertEqual(ReplicaConsoleModel.formatBytes(999_950), "1.0 MB")
        XCTAssertEqual(ReplicaConsoleModel.formatBytes(1_000), "1.0 KB")
        XCTAssertEqual(ReplicaConsoleModel.formatBytes(1_000_000), "1.0 MB")
    }
}
