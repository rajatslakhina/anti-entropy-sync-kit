#!/usr/bin/env python3
"""Flip-and-delete mutation check for AntiEntropySync.

Not mutated, because no input can tell the mutant apart (equivalent): the `max(0, …)` around the
per-pass allowance in Reconciler.swift (recordsFetched never exceeds maxRecordsPerPass).

Each mutant replaces one exact snippet in one source file, builds the package and its tests
(`swift build --build-tests`), runs `swift test`, and restores the file. A mutant is killed only
when it builds and at least one test fails. A mutant that does not compile is reported as
BUILD-FAIL, not as a kill, because it proves nothing about the tests. The script first checks
that every pattern occurs exactly once (exit 1 otherwise), and exits 1 if any mutant survives,
times out or fails to build, so it can gate a commit.

Run from the package root:  python3 scripts/mutation-test.py
"""
import pathlib
import subprocess
import sys
import time

CORE = "Sources/AntiEntropySync/"
UI = "Sources/AntiEntropySyncUI/"
MUTANTS = [
    # (file, original, mutant, what it breaks)
    (CORE + "Primitives.swift", "guard bytes.count == Self.byteCount", "guard bytes.count != Self.byteCount", "digest length check"),
    (CORE + "Primitives.swift", "guard (1...8).contains(fanoutBits)", "guard (1...9).contains(fanoutBits)", "fanout upper bound"),
    (CORE + "Primitives.swift", "guard (1...8).contains(fanoutBits)", "guard (0...8).contains(fanoutBits)", "fanout lower bound"),
    (CORE + "Primitives.swift", "guard (1...Self.maximumLeafBits).contains(depth)", "guard (0...Self.maximumLeafBits).contains(depth)", "depth lower bound"),
    (CORE + "Primitives.swift", "guard (1...Self.maximumLeafBits).contains(depth)", "guard (1...Self.maximumLeafBits + 1).contains(depth)", "depth upper bound"),
    (CORE + "Primitives.swift", "guard leafBits <= Self.maximumLeafBits", "guard leafBits < Self.maximumLeafBits", "leaf bits boundary"),
    (CORE + "Primitives.swift", "return top24 >> (24 - leafBits)", "return top24 >> (23 - leafBits)", "bucket bit selection"),
    (CORE + "Primitives.swift", "guard (0...depth).contains(level)", "guard (0..<depth).contains(level)", "node count range"),
    (CORE + "Primitives.swift", "path.index >= 0 && path.index < nodeCount", "path.index >= 0 && path.index <= nodeCount", "contains upper edge"),
    (CORE + "Primitives.swift", "path.index >= 0 && path.index < nodeCount", "path.index >= -1 && path.index < nodeCount", "contains lower edge"),
    (CORE + "Primitives.swift", "guard contains(path), path.level < depth", "guard contains(path), path.level <= depth", "buckets have no children"),
    (CORE + "Primitives.swift", "lhs.utf8.lexicographicallyPrecedes(rhs.utf8)", "rhs.utf8.lexicographicallyPrecedes(lhs.utf8)", "key order"),
    (CORE + "MerkleTree.swift", "if previous == nil { count += 1 }", "if previous != nil { count += 1 }", "count on insert"),
    (CORE + "MerkleTree.swift", "        hasher.update(data: [0x00])\n", "        hasher.update(data: [0x01])\n", "bucket domain byte"),
    (CORE + "MerkleTree.swift", "        hasher.update(data: [0x01])\n", "        hasher.update(data: [0x00])\n", "internal domain byte"),
    (CORE + "MerkleTree.swift", "            withUnsafeBytes(of: UInt64(key.utf8.count).bigEndian) { hasher.update(bufferPointer: $0) }\n", "", "key length prefix"),
    (CORE + "MerkleTree.swift", "for key in entries.keys.sorted() {", "for key in entries.keys.sorted().reversed() {", "entry order"),
    (CORE + "MerkleTree.swift", "        count -= 1\n        rehash(bucket: bucket)\n", "        rehash(bucket: bucket)\n", "count on remove"),
    (CORE + "MerkleTree.swift", "            index >>= shape.fanoutBits\n", "", "ancestor index"),
    (CORE + "Reconciler.swift", "guard snapshot.root != tree.root else", "guard snapshot.root == tree.root else", "already-in-sync check"),
    (CORE + "Reconciler.swift", "for (key, digest) in remote where local[key] != digest {", "for (key, digest) in remote where local[key] == digest {", "upsert selection"),
    (CORE + "Reconciler.swift", "for key in local.keys where remote[key] == nil {", "for key in local.keys where remote[key] != nil {", "delete selection"),
    (CORE + "Reconciler.swift", "                for key in batch { tree.remove(key) }\n", "", "tree follows deletes"),
    (CORE + "Reconciler.swift", "for batch in deletes.chunked(configuration.maxRecordsPerRequest) {", "for batch in [deletes] {", "delete batch size"),
    (CORE + "Reconciler.swift", "guard payloads.count == batch.count,", "guard payloads.count >= batch.count,", "no unrequested payloads"),
    (CORE + "Reconciler.swift", "for key in batch where Digest.of(payloads[key] ?? Data()) != upserts[key] {", "for key in batch where Digest.of(payloads[key] ?? Data()) == upserts[key] && false {", "payload integrity"),
    (CORE + "Reconciler.swift", "            try await store.apply(upserts: payloads, deletes: [])\n", "", "store gets upserts"),
    (CORE + "Reconciler.swift", "report.outcome = remaining > 0 ?", "report.outcome = remaining >= 0 ?", "partial vs converged"),
    (CORE + "Reconciler.swift", "guard report.restarts < configuration.maxRestarts else", "guard report.restarts <= configuration.maxRestarts else", "restart limit"),
    (CORE + "Reconciler.swift", "MerkleTree.internalHash(of: childHashes[...]) == parentHash", "MerkleTree.internalHash(of: childHashes[...]) != parentHash || true", "children vs parent check"),
    (CORE + "Reconciler.swift", "if tree.hash(at: child) != hash { next.append(child) }", "if tree.hash(at: child) == hash { next.append(child) }", "descend selection"),
    (CORE + "Reconciler.swift", "guard answer.count == chunk.count, chunk.allSatisfy({ answer[$0] != nil }) else {\n                    throw ReconcileError.protocolViolation(.nodeHashes", "guard true else {\n                    throw ReconcileError.protocolViolation(.nodeHashes", "node hash response check"),
    (CORE + "Reconciler.swift", "guard answer.count == chunk.count, chunk.allSatisfy({ answer[$0] != nil }) else {\n                throw ReconcileError.protocolViolation(.bucketListing", "guard true else {\n                throw ReconcileError.protocolViolation(.bucketListing", "bucket response check"),
    (CORE + "Reconciler.swift", "guard payloads.count == batch.count, batch.allSatisfy({ payloads[$0] != nil }) else", "guard payloads.count == batch.count else", "every requested payload present"),
    (CORE + "Reconciler.swift", "for key in entries.keys where shape.bucket(for: key) != bucket {", "for key in entries.keys where shape.bucket(for: key) != bucket && false {", "key in wrong bucket"),
    (CORE + "Reconciler.swift", "MerkleTree.bucketHash(of: entries) == expected", "MerkleTree.bucketHash(of: entries) == expected || true", "bucket listing hash check"),
    (CORE + "Reconciler.swift", "            defer { self.inFlight = nil }\n", "", "in-flight cleared"),
    (CORE + "Reconciler.swift", "if let running = inFlight {", "if let running = inFlight, Bool(\"false\") == true {", "callers join the running pass"),
    (CORE + "Reconciler.swift", "self.maxRecordsPerPass = max(1, maxRecordsPerPass)", "self.maxRecordsPerPass = max(0, maxRecordsPerPass)", "budget clamp"),
    (CORE + "Reconciler.swift", "self.maxRestarts = max(0, maxRestarts)", "self.maxRestarts = maxRestarts", "restart clamp"),
    (CORE + "Reconciler.swift", "return overflow ? (rhs > 0 ? Int.max : Int.min) : sum", "return overflow ? (rhs < 0 ? Int.max : Int.min) : sum", "saturating add direction"),
    (CORE + "Reconciler.swift", "self.maxPathsPerRequest = max(1, maxPathsPerRequest)", "self.maxPathsPerRequest = maxPathsPerRequest", "paths-per-request clamp"),
    (CORE + "Reconciler.swift", "self.maxRecordsPerRequest = max(1, maxRecordsPerRequest)", "self.maxRecordsPerRequest = max(2, maxRecordsPerRequest)", "records-per-request clamp"),
    (CORE + "Reconciler.swift", "return (lhs < 0) == (rhs < 0) ? Int.max : Int.min", "return (lhs < 0) != (rhs < 0) ? Int.max : Int.min", "saturating multiply sign"),
    (CORE + "Reconciler.swift", "                try await store.apply(upserts: [:], deletes: batch)\n                for key in batch { tree.remove(key) }\n", "                for key in batch { tree.remove(key) }\n                try await store.apply(upserts: [:], deletes: batch)\n", "tree changes after the store (deletes)"),
    (CORE + "Reconciler.swift", "        report.roundTrips = Saturating.add(report.roundTrips, 1)\n        let snapshot", "        let snapshot", "count snapshot requests"),
    (CORE + "Reconciler.swift", "                report.roundTrips = Saturating.add(report.roundTrips, 1)\n                let answer = try await source.nodeHashes", "                let answer = try await source.nodeHashes", "count node-hash requests"),
    (CORE + "Reconciler.swift", "            report.roundTrips = Saturating.add(report.roundTrips, 1)\n            let answer = try await source.bucketEntries", "            let answer = try await source.bucketEntries", "count listing requests"),
    (CORE + "Reconciler.swift", "            report.roundTrips = Saturating.add(report.roundTrips, 1)\n            let payloads = try await source.payloads", "            let payloads = try await source.payloads", "count payload requests"),
    (CORE + "Primitives.swift", "return byte < 0x10 ? \"0\" + digits : digits", "return byte <= 0x10 ? \"0\" + digits : digits", "hex padding"),
    (CORE + "MerkleTree.swift", "if buckets[bucket]?.isEmpty == true { buckets[bucket] = nil }", "_ = 0", "empty bucket removed"),
    (CORE + "InMemory.swift", "self.retainedSnapshots = max(1, retainedSnapshots)", "self.retainedSnapshots = retainedSnapshots", "retention clamp"),
    (CORE + "InMemory.swift", "for bucket in buckets where (0..<shape.bucketCount).contains(bucket) {", "for bucket in buckets where (-1..<shape.bucketCount + 1).contains(bucket) {", "reference server bucket range"),
    (UI + "ReplicaConsoleModel.swift", "            lastReport = nil\n            lastError = error", "            lastError = error", "refused pass clears the report"),
    (UI + "ReplicaConsoleModel.swift", "        serverRevision += 1\n", "", "change server revision"),
    (UI + "SampleCorpus.swift", "self.articles = min(max(1, articles), Self.maximumArticles)", "self.articles = max(1, articles)", "corpus size clamp"),
    (UI + "SampleCorpus.swift", "var vectorRNG = SplitMix64(seed: rng.next() ^ modelHash)", "var vectorRNG = SplitMix64(seed: rng.next())", "model changes the vector"),
    (UI + "ReplicaConsoleModel.swift", "return overflow ? Int.max : sum\n    }\n\n    /// Bytes", "return sum\n    }\n\n    /// Bytes", "total bytes saturate"),
    (CORE + "Reconciler.swift", "let allowance = max(0, configuration.maxRecordsPerPass - report.recordsFetched)", "let allowance = max(0, configuration.maxRecordsPerPass)", "budget covers restarts"),
    (CORE + "Reconciler.swift", "        let result = await task.result\n", "        let result = await withTaskCancellationHandler { await task.result } onCancel: { task.cancel() }\n", "caller cancel does not cancel the pass"),
    (CORE + "Reconciler.swift", "guard snapshot.shape == tree.shape else {", "guard snapshot.shape == tree.shape || true else {", "shape check"),
    (UI + "SampleCorpus.swift", "self.chunksPerArticle = min(max(1, chunksPerArticle), Self.maximumChunksPerArticle)", "self.chunksPerArticle = min(max(0, chunksPerArticle), Self.maximumChunksPerArticle)", "chunks lower clamp"),
    (UI + "SampleCorpus.swift", "self.chunksPerArticle = min(max(1, chunksPerArticle), Self.maximumChunksPerArticle)", "self.chunksPerArticle = max(1, chunksPerArticle)", "chunks upper clamp"),
    (UI + "SampleCorpus.swift", "self.articles = min(max(1, articles), Self.maximumArticles)", "self.articles = min(articles, Self.maximumArticles)", "articles lower clamp"),
    (UI + "ReplicaConsoleModel.swift", "    public func run(_ scenario: Scenario) async {\n        guard !isBusy else { return }\n", "    public func run(_ scenario: Scenario) async {\n", "run ignored while busy"),
    (UI + "ReplicaConsoleModel.swift", "    public func changeServer() async {\n        guard !isBusy else { return }\n", "    public func changeServer() async {\n", "change ignored while busy"),
    (UI + "ReplicaConsoleModel.swift", "    public func sync(budget: Int? = nil) async {\n        guard !isBusy else { return }\n", "    public func sync(budget: Int? = nil) async {\n", "sync ignored while busy"),
    (UI + "ReplicaConsoleModel.swift", "if bytes >= 999_950 {", "if bytes > 999_950 {", "MB boundary"),
    (UI + "ReplicaConsoleModel.swift", "if bytes >= 1_000 {", "if bytes > 1_000 {", "KB boundary"),
    (CORE + "Reconciler.swift", "report.outcome = changedEarlier ? .converged : .alreadyInSync", "report.outcome = .alreadyInSync", "converged after a restart"),
    (CORE + "Reconciler.swift", "report.recordsFetched > 0 || report.recordsDeleted > 0", "report.recordsFetched > 0", "converged after deletes and a restart"),
    (CORE + "Reconciler.swift", "guard answer.count == chunk.count, chunk.allSatisfy({ answer[$0] != nil }) else {\n                    throw", "guard answer.count >= chunk.count, chunk.allSatisfy({ answer[$0] != nil }) else {\n                    throw", "no extra node hashes"),
    (CORE + "Reconciler.swift", "guard answer.count == chunk.count, chunk.allSatisfy({ answer[$0] != nil }) else {\n                throw", "guard answer.count >= chunk.count, chunk.allSatisfy({ answer[$0] != nil }) else {\n                throw", "no extra buckets"),
    (CORE + "Reconciler.swift", "let changedEarlier = report.recordsFetched > 0 ||", "let changedEarlier = report.recordsFetched >= 0 ||", "fetched-earlier boundary"),
    (CORE + "Reconciler.swift", "report.recordsFetched > 0 || report.recordsDeleted > 0", "report.recordsFetched > 0 || report.recordsDeleted >= 0", "deleted-earlier boundary"),
    (CORE + "InMemory.swift", "        guard current.tree.root != before else { return }\n", "", "unchanged write keeps the id"),
    (UI + "ReplicaConsoleModel.swift", "guard scenario != .firstSync else { return }", "guard scenario == .firstSync else { return }", "first sync stops after one pass"),
    (CORE + "Reconciler.swift", "                report.nodeHashesReceived = Saturating.add(report.nodeHashesReceived, answer.count)\n", "", "count hashes per chunk"),
    (CORE + "Reconciler.swift", "            report.bucketsListed = Saturating.add(report.bucketsListed, answer.count)\n", "", "count listings per chunk"),
    (CORE + "Reconciler.swift", "                report.metadataBytes = Saturating.add(report.metadataBytes, Saturating.multiply(answer.count, Digest.byteCount))\n                received.merge(answer) { _, new in new }\n            }\n", "                received.merge(answer) { _, new in new }\n            }\n            report.metadataBytes = Saturating.add(report.metadataBytes, Saturating.multiply(received.count, Digest.byteCount))\n", "hash metadata counted per chunk"),
    (CORE + "Reconciler.swift", "            report.bucketsListed = Saturating.add(report.bucketsListed, answer.count)\n            for entries in answer.values {\n                report.entriesReceived = Saturating.add(report.entriesReceived, entries.count)\n                for key in entries.keys {\n                    report.metadataBytes = Saturating.add(report.metadataBytes, Saturating.add(key.utf8.count, Digest.byteCount))\n                }\n            }\n            listings.merge(answer) { _, new in new }\n        }\n", "            listings.merge(answer) { _, new in new }\n        }\n        report.bucketsListed = Saturating.add(report.bucketsListed, listings.count)\n        for entries in listings.values {\n            report.entriesReceived = Saturating.add(report.entriesReceived, entries.count)\n            for key in entries.keys {\n                report.metadataBytes = Saturating.add(report.metadataBytes, Saturating.add(key.utf8.count, Digest.byteCount))\n            }\n        }\n", "listings counted per chunk (moved after the loop)"),
    (CORE + "Reconciler.swift", "let step = Swift.max(1, size)", "let step = size", "chunk size clamp"),
    (UI + "ReplicaConsoleModel.swift", "if report.recordsDeleted > 0 {", "if report.recordsDeleted >= 0 {", "deleted text"),
    (UI + "ReplicaConsoleModel.swift", "if report.restarts > 0 {", "if report.restarts >= 0 {", "restart text"),
    (UI + "ReplicaConsoleModel.swift", "report.restarts == 1 ? \"\" : \"s\"", "report.restarts != 1 ? \"\" : \"s\"", "restart plural"),
    (CORE + "InMemory.swift", "retained.keys.sorted().suffix(retainedSnapshots)", "retained.keys.sorted().suffix(retainedSnapshots + 1)", "snapshot retention"),
    (CORE + "InMemory.swift", "guard let state = retained[snapshot.id], state.tree.root == snapshot.root else {", "guard let state = retained[snapshot.id] ?? Optional(current) else {", "expired snapshots refused"),
]


def check_patterns() -> bool:
    ok = True
    for index, (path, original, _, what) in enumerate(MUTANTS, 1):
        hits = pathlib.Path(path).read_text().count(original)
        if hits != 1:
            print(f"BAD {index} ({what}): pattern occurs {hits} times in {path}")
            ok = False
    return ok


def run_tests(timeout: int) -> str:
    """Returns "build-fail", "timeout", "failed" (a test failed) or "passed"."""
    try:
        build = subprocess.run(["swift", "build", "--build-tests"], capture_output=True, text=True, timeout=timeout)
        if build.returncode != 0:
            return "build-fail"
        result = subprocess.run(["swift", "test", "--skip-build"], capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return "timeout"
    return "passed" if result.returncode == 0 else "failed"


def main() -> int:
    if not check_patterns():
        return 1
    print(f"{len(MUTANTS)} patterns each occur exactly once")
    if run_tests(600) != "passed":
        print("the unmutated suite does not pass; stopping")
        return 1
    killed, survived, timed_out, build_failed = 0, [], [], []
    start = time.time()
    for index, (path, original, mutant, what) in enumerate(MUTANTS, 1):
        file = pathlib.Path(path)
        source = file.read_text()
        file.write_text(source.replace(original, mutant, 1))
        try:
            outcome = run_tests(600)
        finally:
            file.write_text(source)
        if outcome == "failed":
            killed += 1
            print(f"killed   {index:2} {what}", flush=True)
        elif outcome == "build-fail":
            build_failed.append(what)
            print(f"BUILD-FAIL {index:2} {what}", flush=True)
        elif outcome == "timeout":
            timed_out.append(what)
            print(f"TIMEOUT  {index:2} {what}", flush=True)
        else:
            survived.append(what)
            print(f"SURVIVED {index:2} {what}", flush=True)
    print(f"{killed} of {len(MUTANTS)} killed; {len(survived)} survived; {len(timed_out)} timed out; "
          f"{len(build_failed)} failed to build; {time.time() - start:.0f} s")
    return 0 if not survived and not timed_out and not build_failed else 1


if __name__ == "__main__":
    sys.exit(main())
