#!/usr/bin/env python3
"""Flip-and-delete mutation check for AntiEntropySync.

Each mutant replaces one exact snippet in one source file, runs `swift test`, and restores the
file. A mutant is killed when the build or any test fails. The script first checks that every
pattern occurs exactly once (exit 1 otherwise), and exits 1 if any mutant survives or times
out, so it can gate a commit.

Run from the package root:  python3 scripts/mutation-test.py
"""
import pathlib
import subprocess
import sys
import time

CORE = "Sources/AntiEntropySync/"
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
    (CORE + "Reconciler.swift", "if inFlight?.generation == generation { inFlight = nil }", "if inFlight?.generation != generation { inFlight = nil }", "in-flight cleared"),
    (CORE + "Reconciler.swift", "if let running = inFlight {", "if let running = inFlight, Bool(\"false\") == true {", "callers join the running pass"),
    (CORE + "Reconciler.swift", "self.maxRecordsPerPass = max(1, maxRecordsPerPass)", "self.maxRecordsPerPass = max(0, maxRecordsPerPass)", "budget clamp"),
    (CORE + "Reconciler.swift", "self.maxRestarts = max(0, maxRestarts)", "self.maxRestarts = maxRestarts", "restart clamp"),
    (CORE + "Reconciler.swift", "return overflow ? (rhs > 0 ? Int.max : Int.min) : sum", "return overflow ? (rhs < 0 ? Int.max : Int.min) : sum", "saturating add direction"),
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
    try:
        result = subprocess.run(["swift", "test"], capture_output=True, text=True, timeout=timeout)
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
    killed, survived, timed_out = 0, [], []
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
        elif outcome == "timeout":
            timed_out.append(what)
            print(f"TIMEOUT  {index:2} {what}", flush=True)
        else:
            survived.append(what)
            print(f"SURVIVED {index:2} {what}", flush=True)
    print(f"{killed} of {len(MUTANTS)} killed; {len(survived)} survived; {len(timed_out)} timed out; "
          f"{time.time() - start:.0f} s")
    return 0 if not survived and not timed_out else 1


if __name__ == "__main__":
    sys.exit(main())
