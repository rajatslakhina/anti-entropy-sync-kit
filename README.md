# AntiEntropySync

**Keep an on-device copy of a server corpus in sync by comparing hashes, not by downloading it again or asking the server for a change log.**

An app that does retrieval on the device (help-centre search, an offline assistant, a RAG cache) has to keep thousands of chunks and their embeddings in step with a server that keeps changing them. AntiEntropySync is a Swift package that does this with a Merkle tree, the anti-entropy technique Dynamo and Cassandra use between replicas, built for an iPhone replica with an untrusted delivery path in between.

In the demo's default scenario the server re-embeds one article with a new model (10 chunks), deletes 2 chunks and adds 3. The replica of 4,000 chunks finds and applies exactly those 15 changes in **6 requests and 21.2 KB** (7.5 KB of payloads and an estimated 13.7 KB of hashes and listings), where downloading everything again would cost 2.3 MB. The numbers are pinned by `ScenarioTests`.

- Demo app: [anti-entropy-sync-kit-demo-app](https://github.com/rajatslakhina/anti-entropy-sync-kit-demo-app) (separate repository; it depends on this package by its GitHub URL, pinned to a release)
- Release notes, with the build, test and mutation results for each tag: [Releases](https://github.com/rajatslakhina/anti-entropy-sync-kit/releases)

## Why this matters

The usual ways to keep a replica fresh each break somewhere that matters on a phone:

| Approach | What goes wrong |
|---|---|
| Download everything again | Cost grows with the corpus, not with what changed. The demo's 4,000 chunks are 2.3 MB every time. |
| Server change log with a per-client cursor | The server keeps a log and tombstones for every delete, forever, or until it compacts them. A device that was offline past compaction has to start again from nothing, and the server has to answer "what changed since cursor N" per client. |
| Client uploads every (key, digest) pair | Upload grows with the corpus, on the slowest link. |
| **Merkle anti-entropy (this package)** | Requests grow with the tree's depth, bytes grow with the number of changes, and the server keeps no state per client: no cursor, no log, no tombstones. A delete is simply a key missing from a bucket listing. |

The second reason is trust. Hashes and payloads can come from a CDN or a cache. The replica trusts exactly one value, the snapshot's root hash (fetched from the origin over an authenticated channel), and checks everything else against it: each set of children against its parent, each bucket listing against its bucket hash, each payload against its listed SHA-256. As long as the root itself came from your origin (and SHA-256 holds), a bad cache edge cannot get a forged or corrupted chunk into the replica: the pass refuses it.

## How a pass works

```
openSnapshot ─▶ root equal? ──yes──▶ .alreadyInSync (1 request)
                    │ no
                    ▼
   level 1 … depth: ask for the children of the nodes that differ (batched per level),
                    check that they hash to their (already verified) parent
                    ▼
   differing buckets: list their (key, digest) entries, check each listing against its bucket hash
                    ▼
   delete local keys the snapshot lacks ─▶ download changed payloads in batches,
   verify every payload's SHA-256, apply each batch atomically ─▶ .converged
```

With the default 16-way, depth-3 tree (4,096 buckets), a pass with a handful of changes costs 1 + 3 + 1 + 1 = **6 requests** however large the corpus is, because each level's requests are batched (`maxPathsPerRequest`, default 1,024).

```swift
import AntiEntropySync

let reconciler = try await Reconciler(
    store: myStore,                 // your ReplicaStore: durable payloads, atomic batches
    source: myServerClient,         // your ReplicaSource: four calls against a pinned snapshot
    shape: .standard,               // must match the server's shape
    configuration: ReconcilerConfiguration(maxRecordsPerPass: 2_000)
)
let report = try await reconciler.reconcile()
switch report.outcome {
case .alreadyInSync, .converged: break
case .partial(let remaining): scheduleAnotherPass(remaining)   // budget reached; the next pass carries on
}
```

Add it to a package:

```swift
.package(url: "https://github.com/rajatslakhina/anti-entropy-sync-kit.git", from: "1.0.0")
```

## What's in it

| Type | Role |
|---|---|
| `TreeShape` | Fan-out and depth both sides share. Validated: 2 to 256 children, at most 2^16 buckets. A key's bucket is the top bits of SHA-256(key), so the shape does not depend on the data and nodes line up one to one. |
| `MerkleTree` | Fixed-shape tree over (key, digest) entries, used on both sides. Updates rehash one bucket and its ancestors. Domain-separated hashing: buckets are `SHA-256(0x00 ‖ length-prefixed sorted entries)`, internal nodes `SHA-256(0x01 ‖ children)`. Pinned by golden vectors computed with Python's `hashlib`. |
| `RecordKey` | A key is its exact UTF-8 bytes. Swift's `String ==` calls "café" (one scalar) and "cafe" + combining accent equal; their bytes hash to different buckets, so here they are two different keys. |
| `ReplicaSource` / `ReplicaStore` | The two ports: the server's four read calls against a `SnapshotHandle`, and your durable store with atomic batches. |
| `Reconciler` | An actor that runs one pass at a time. A call that arrives during a pass joins it and gets its report. |
| `ReconcileReport` | What a pass cost: requests, hashes, buckets and entries listed, records fetched and deleted, payload bytes, an estimate of metadata bytes, restarts. |
| `ReconcileError` | `shapeMismatch`, `protocolViolation(…)` (six kinds), `integrityFailure(key)`, `snapshotChurn(restarts:)`. |
| `InMemoryReplicaSource` / `InMemoryReplicaStore` | A reference server and store, used by the tests and the demo. Not a production server (see Honest limits). |
| `AntiEntropySyncUI` | Demo support: the console view and model, a seeded synthetic corpus and a fault-injecting source. A separate product, so the core has no SwiftUI dependency. Its API is not covered by semantic versioning and may change in any release. |

## Design decisions

**One trusted value.** Only `openSnapshot`'s root is trusted. A child set that does not hash to its parent, a bucket listing that does not hash to its bucket, a key listed under a bucket it does not belong in, a missing or unrequested hash, bucket or payload: each stops the pass with a `protocolViolation`. A payload whose SHA-256 is not its listed digest stops it with `integrityFailure`. A whole payload batch is verified before any of it is applied.

**Pinned snapshots, bounded restarts.** Every request names the snapshot the pass opened, so the pass compares against one consistent tree while the server keeps writing. If the server stops retaining that snapshot it throws `snapshotExpired`; the pass opens a new one and starts over, at most `maxRestarts` times (default 3), then gives up with `snapshotChurn`. Starting over is cheap: whatever the first attempt applied is already in the store and simply no longer differs.

**Convergence is the checkpoint.** No progress is persisted. Every applied batch is real progress, because the next pass only finds what still differs. A crash, a refused batch, a budget cut-off or an expired snapshot all recover the same way: run another pass.

**The tree is derived state.** The tree is never written to disk. `Reconciler.init` rebuilds it from `ReplicaStore.loadDigests()`, so a crash between a store write and a tree update cannot leave them out of step. The tree changes only after the store call returns.

**Bounded work per pass.** `maxRecordsPerPass` caps the payloads one pass downloads (in key byte order, so passes are deterministic); the pass reports `.partial(remainingUpserts:)` and the next one continues. Deletes download nothing, so the budget does not count them. `maxRecordsPerRequest` sizes each download and each store batch, deletes included; `maxPathsPerRequest` caps each hash or listing request. All three are clamped to at least 1.

**One pass at a time.** `Reconciler` is an actor and keeps the running pass in a task. Concurrent callers share it rather than racing on the tree. Every count in a report covers all attempts of the pass and saturates instead of trapping.

### Trade-offs and rejected alternatives

- **Requests versus bytes.** A wider tree means fewer levels and fewer requests, but each differing node costs `fanout` hashes. 16-way, depth 3 is the default for a few thousand records; `TreeShape` lets you choose.
- **Many scattered changes.** When most buckets differ, the walk costs about one hash per node plus a listing of most buckets, and it is pure overhead. Measured in the demo: a first sync into an empty replica costs 2.6 MB (73 requests) against 2.3 MB of payloads. A team that expects corpus-wide rewrites (re-embedding everything with a new model), or that is filling an empty replica, should ship a bulk snapshot and use anti-entropy for the changes after it.
- **A fixed, data-independent shape** instead of key-range splitting (prolly trees, B-tree-shaped Merkle trees). Fixed buckets make node positions identical on both sides with no negotiation, at the cost of choosing the size up front. Changing the shape means rebuilding on both sides; the reconciler refuses a mismatch rather than guessing.
- **Probabilistic set reconciliation** (Bloom filters, invertible Bloom lookup tables) can need fewer round trips, but decoding can fail and needs a fallback. Rejected for a path where every answer has to be checkable.
- **Version vectors** solve multi-writer conflicts this package does not have: it keeps a read replica of one authoritative server.
- **CloudKit or a sync SDK.** CloudKit's change tokens are a server-side change log run by Apple, and they need your data to live in CloudKit. This package is for a corpus on your own backend, served through any cache or CDN, with every byte checked on the device.

## Honest limits

- **One direction only.** The server is the source of truth; the replica follows it. There are no client writes, conflicts or merges.
- **The root's authenticity is your transport's job.** The package checks everything against the root but does not sign it. Fetch `openSnapshot` from your origin over TLS (with pinning if your threat model needs it), or add a signature check in your `ReplicaSource`.
- **No wire format or server ships.** `ReplicaSource` is a protocol; you write the network client and the server endpoints. `InMemoryReplicaSource` shows what the server must do, but it copies the whole corpus for every retained snapshot, which a real server would replace with persisted snapshots.
- **Your store must apply batches atomically.** The reconciler updates its tree only after `apply` returns. A store that reports success for a write it dropped is not noticed by the running reconciler; a reconciler opened afterwards rebuilds its tree from what the store really holds and repairs the gap (tested).
- **Cancelling a caller does not cancel the pass.** The shared pass runs to completion, so the next caller is never left with half a pass.
- **`metadataBytes` is an estimate** (32 bytes per hash, key length + 32 per listed entry), not a measurement of any wire format.
- **SHA-256 collisions are assumed not to happen.**
- **The sample corpus is synthetic**: generated text and random bytes standing in for embedding vectors, not output of a real embedding model.
- **Not yet used in a shipping app.** The figures here come from the tests and the demo's synthetic corpus.
- iOS 17 and macOS 14 or later. The tests run on macOS; CI also builds both modules for the iOS Simulator, and the demo app ran on an iOS Simulator. Nothing has run on a physical device.

## Verification

- `swift build -Xswiftc -warnings-as-errors` and `swift test -Xswiftc -warnings-as-errors` run in CI on every push to `main` (see the [Actions tab](https://github.com/rajatslakhina/anti-entropy-sync-kit/actions)); a second CI job builds both modules for the iOS Simulator.
- 67 XCTest tests cover the tree's boundaries and golden hash vectors, convergence and exact request counts, budgets at and around the limit, snapshot expiry and churn, eleven kinds of lying or broken server answer, store failures, and concurrent callers. Tests that wait on a concurrent event bound the wait, so a broken implementation fails instead of hanging.
- `scripts/mutation-test.py` applies 43 deliberate bugs (flipped comparisons, removed checks, wrong domain bytes, broken clamps) one at a time and requires the suite to fail on every one. It runs locally, not in CI (it takes several minutes). Each release's notes give its result for that tag.
- The demo app was run on an iOS Simulator for each scenario, with screenshots in the [demo repository](https://github.com/rajatslakhina/anti-entropy-sync-kit-demo-app).

## License

MIT
