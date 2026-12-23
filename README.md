# AntiEntropySync

**Keep an on-device copy of a server corpus in sync by comparing hashes, not by downloading it again or asking the server for a change log.**

An app that does retrieval on the device (help-centre search, an offline assistant, a RAG cache) has to keep thousands of chunks and their embeddings in step with a server that keeps changing them. AntiEntropySync is a Swift package that does this with a Merkle tree, the anti-entropy technique Dynamo and Cassandra use between replicas, built for an iPhone replica with an untrusted delivery path in between.

In the demo's default scenario the server re-embeds one article with a new model (10 chunks), deletes 2 chunks and adds 3. The replica of 4,000 chunks finds and applies exactly those 15 changes in **6 requests and 21.2 KB** (7.5 KB of payloads and an estimated 13.7 KB of hashes and listings), where downloading everything again would cost 2.3 MB. The numbers are pinned by `ScenarioTests`.

<p align="center">
  <img src="docs/demo-reembed.png" width="300" alt="The demo after the re-embed scenario: server and replica roots match; 14 subtrees repaired; the last pass converged in 6 requests, fetching 13 of 4,001 records, 21.2 KB against a 2.3 MB full re-download.">
</p>

- Demo app: [anti-entropy-sync-kit-demo-app](https://github.com/rajatslakhina/anti-entropy-sync-kit-demo-app) (separate repository; it depends on this package by its GitHub URL, pinned to one exact release)
- Release notes, with the build, test and mutation results for each tag: [Releases](https://github.com/rajatslakhina/anti-entropy-sync-kit/releases)

## Why this matters

The usual ways to keep a replica fresh each break somewhere that matters on a phone:

| Approach | What goes wrong |
|---|---|
| Download everything again | Cost grows with the corpus, not with what changed. The demo's 4,000 chunks are 2.3 MB every time. |
| Server change log with a per-client cursor | The server keeps a log and tombstones for every delete, forever, or until it compacts them. A device that was offline past compaction has to start again from nothing, and the server has to answer "what changed since cursor N" per client. |
| Client uploads every (key, digest) pair | Upload grows with the corpus, on the slowest link. |
| **Merkle anti-entropy (this package)** | Requests grow with the tree's depth (while each level fits in one request) plus one per batch of changed records; bytes grow with the number of changes times (fanout × depth node hashes of 32 bytes plus the entries in each changed bucket), plus the changed payloads. The server keeps no state per client: no cursor, no log, no tombstones. A delete is simply a key missing from a bucket listing. |

The second reason is trust. Hashes and payloads can come from a CDN or a cache. Within a pass the replica trusts exactly one value, the snapshot's root hash (fetched from the origin over an authenticated channel), and checks everything else against it: each set of children against its parent, each bucket listing against its bucket hash, each payload against its listed SHA-256. As long as the root itself came from your origin (and SHA-256 holds), a bad cache edge cannot get a forged or corrupted chunk into the replica: the pass refuses it. That is integrity, not confidentiality: a cache can still read what passes through it (see Honest limits).

## How a pass works

```
openSnapshot ─▶ root equal? ──yes──▶ .alreadyInSync (1 request; .converged if an earlier attempt of this pass changed records)
                    │ no
                    ▼
   level 1 … depth: ask for the children of the nodes that differ (batched per level),
                    check that they hash to their (already verified) parent
                    ▼
   differing buckets: list their (key, digest) entries, check each listing against its bucket hash
                    ▼
   delete local keys the snapshot lacks ─▶ download changed payloads in batches,
   verify every payload's SHA-256, apply each batch atomically ─▶ .converged, or .partial at maxRecordsPerPass
```

With the default 16-way, depth-3 tree (4,096 buckets), a pass that downloads a handful of changed records costs 1 + 3 + 1 + 1 = **6 requests** (5 if it only deletes, since deletes download nothing), because each level's requests are batched (`maxPathsPerRequest`, default 1,024). Requests rise when a level needs more than 1,024 paths or a pass downloads more than `maxRecordsPerRequest` (default 64) records: the first sync of 4,000 records takes 73.

```swift
import AntiEntropySync

let reconciler = try await Reconciler(
    store: myStore,                 // your ReplicaStore: durable payloads, atomic batches
    source: myServerClient,         // your ReplicaSource: four calls against a pinned snapshot
    shape: .standard,               // must match the server's shape
    configuration: ReconcilerConfiguration(maxRecordsPerPass: 2_000)
)
do {
    let report = try await reconciler.reconcile()
    switch report.outcome {
    case .alreadyInSync, .converged: enableRetrieval()            // the replica is one snapshot again
    case .partial(let remaining): scheduleAnotherPass(remaining)  // budget reached; the next pass carries on
    }
} catch ReconcileError.integrityFailure, ReconcileError.protocolViolation, ReconcileError.snapshotChurn {
    // A cache served something the root does not vouch for, or kept claiming the snapshot
    // expired (an edge can fake that too; see Honest limits). `myServerClient` is your source,
    // an actor (or other Sendable reference type) so this switch reaches the copy the
    // reconciler holds. Turn it back off after a pass converges.
    await myServerClient.setBypassCache(true)
    scheduleAnotherPass()               // your own retry policy; the next pass skips what already landed
} catch ReconcileError.shapeMismatch {
    reportConfigurationError()          // server and app disagree on the tree shape: retrying cannot help
} catch {
    scheduleAnotherPass()               // network or store errors: retry later
}
```

Build and test it (Xcode 16.4 or later; CI runs the tests on macOS 15 and macOS 26):

```sh
git clone https://github.com/rajatslakhina/anti-entropy-sync-kit.git && cd anti-entropy-sync-kit
swift test
python3 scripts/mutation-test.py   # optional: several minutes
```

Add it to a package:

```swift
.package(url: "https://github.com/rajatslakhina/anti-entropy-sync-kit.git", from: "1.0.1")
// and in your target's dependencies:
.product(name: "AntiEntropySync", package: "anti-entropy-sync-kit")
```

## What's in it

| Type | Role |
|---|---|
| `TreeShape` | Fan-out and depth both sides share. Validated: 2 to 256 children, at most 2^16 buckets. A key's bucket is the top bits of SHA-256(key), so the shape does not depend on the data and nodes line up one to one. |
| `MerkleTree` | Fixed-shape tree over (key, digest) entries, used on both sides. Updates rehash one bucket and its ancestors. Domain-separated hashing: buckets are `SHA-256(0x00 ‖ length-prefixed sorted entries)`, internal nodes `SHA-256(0x01 ‖ children)`. Pinned by golden vectors computed with Python's `hashlib`. |
| `RecordKey` | A key is its exact UTF-8 bytes. Swift's `String ==` calls "café" (one scalar) and "cafe" + combining accent equal; their bytes hash to different buckets, so here they are two different keys. |
| `ReplicaSource` / `ReplicaStore` | The two ports: the server's four read calls against a `SnapshotHandle`, and your durable store with atomic batches. |
| `Reconciler` | An actor that runs one pass at a time. A call that arrives during a pass joins it and gets its result (report or error), which reflects the snapshot that pass pinned; a call after the pass ends starts a new one. |
| `ReconcileReport` | What a pass cost: requests, hashes, buckets and entries listed, records fetched and deleted, payload bytes, an estimate of metadata bytes, restarts. |
| `ReconcileError` | `shapeMismatch`, `protocolViolation(…)` (six kinds), `integrityFailure(key)`, `snapshotChurn(restarts:)`. |
| `InMemoryReplicaSource` / `InMemoryReplicaStore` | A reference server and store, used by the tests and the demo. Not a production server (see Honest limits). |
| `AntiEntropySyncUI` | Demo support: the console view and model, a seeded synthetic corpus and a fault-injecting source. A separate product, so the core has no SwiftUI dependency. Its API is not covered by semantic versioning and may change in any release. |

## What you build

| Piece | What it has to do |
|---|---|
| Server: `openSnapshot` | Pin the current state and return (id, root, shape, record count). Keep each snapshot readable for as long as a pass may take (minutes, not days); `InMemoryReplicaSource` keeps the last N. |
| Server: `nodeHashes`, `bucketEntries`, `payloads` | Read-only lookups against that snapshot's tree and data. They can be served from a cache or CDN, because the replica checks every answer. |
| Server: the tree | A `MerkleTree` (this package, or the same hashing in your server's language) updated on every write. Per write: SHA-256 of the payload and of the key, one bucket hash over that bucket's entries, and `depth` internal hashes. |
| App: `ReplicaStore` | Durable payloads, `loadDigests()` at launch returning digests of the bytes actually stored (recomputed, or written in the same transaction as each payload), and `apply(upserts:deletes:)` in one transaction (for example one SQLite transaction). |
| App: `ReplicaSource` client | The four calls over your API, with timeouts, response-size caps, and an origin-only (cache-bypass) mode that the app switches on after it catches `integrityFailure`, `protocolViolation` or `snapshotChurn`. |

## Design decisions

**One trusted value.** Only `openSnapshot`'s root is trusted. A child set that does not hash to its parent, a bucket listing that does not hash to its bucket, a key listed under a bucket it does not belong in, a missing or unrequested hash, bucket or payload: each stops the pass with a `protocolViolation`. A payload whose SHA-256 is not its listed digest stops it with `integrityFailure`. A whole payload batch is verified before any of it is applied.

**Pinned snapshots, bounded restarts.** Every request names the snapshot the pass opened, so the pass compares against one consistent tree while the server keeps writing. If the server stops retaining that snapshot it throws `snapshotExpired`; the pass opens a new one and starts over, at most `maxRestarts` times (default 3), then gives up with `snapshotChurn`. Starting over costs no repeated payloads (whatever the first attempt applied is already in the store and no longer differs), but it does repeat the walk and the listings.

**Convergence is the checkpoint.** No progress is persisted. Every applied batch is real progress, because the next pass only finds what still differs. A crash, a refused batch, a budget cut-off or an expired snapshot all recover the same way, by running another pass, provided the source eventually serves correct bytes (see Honest limits).

**The tree is derived state.** The tree is never written to disk. `Reconciler.init` rebuilds it from `ReplicaStore.loadDigests()`, so a crash between a store write and a tree update cannot leave them out of step. The tree changes only after the store call returns.

**Bounded downloads per pass.** `maxRecordsPerPass` caps the payloads one pass downloads, across its restarts too. It bounds payloads only: every pass, partial or not, still walks and lists the whole outstanding difference, so its requests, metadata bytes, hashing and memory grow with that difference, not with the budget. In the demo's budget scenario the second budget pass spends 12.4 KB to fetch 5 records, 9.5 KB of it on the walk and the listings. A pass that reaches the budget applies upserts in key byte order (so passes are deterministic), reports `.partial(remainingUpserts:)`, and the next pass continues. A large difference is still a job for a bulk snapshot, not for many small passes. Deletes download nothing, so the budget does not count them. `maxRecordsPerRequest` sizes each download and each store batch, deletes included; `maxPathsPerRequest` caps each hash or listing request. All three are clamped to at least 1.

**One pass at a time.** `Reconciler` is an actor and keeps the running pass in a task. Concurrent callers share it rather than racing on the tree. Every count in a report covers all attempts of the pass and saturates instead of trapping.

### Trade-offs and rejected alternatives

- **Requests versus bytes.** A wider tree means fewer levels and fewer requests, but each differing node costs `fanout` hashes. 16-way, depth 3 is the default for a few thousand records; `TreeShape` lets you choose.
- **Bucket occupancy.** A changed key costs a listing of its whole bucket, about 1 + records ÷ buckets entries. With 4,096 buckets and the demo's 4,000 records that is about two per change (the demo lists 25 entries for 15 changes). Buckets are capped at 65,536, so a corpus of 1 million records lists about 16 entries per change and 10 million about 150; beyond that it needs a deeper design (two-level trees or key-range splitting).
- **Batched requests versus cacheable URLs.** Each call batches many paths, buckets or keys for one snapshot, which keeps a pass to a handful of requests but makes each response specific to one replica's differences, so a CDN will rarely have it cached. The alternative is one URL per node, per bucket and per payload digest (payloads addressed by digest never change and can be cached forever), at the cost of many more requests. This package batches, because round trips dominate on a phone; a `ReplicaSource` can still fetch payloads by digest from a CDN, since the reconciler checks each one.
- **Many scattered changes.** When most buckets differ, the walk costs about one hash per node plus a listing of most buckets, and it is pure overhead. Measured in the demo: a first sync into an empty replica costs 2.6 MB (73 requests) against 2.3 MB of payloads. A team that expects corpus-wide rewrites (re-embedding everything with a new model), or that is filling an empty replica, should ship a bulk snapshot and use anti-entropy for the changes after it.
- **A fixed, data-independent shape** instead of key-range splitting (prolly trees, B-tree-shaped Merkle trees). Fixed buckets make node positions identical on both sides with no negotiation, at the cost of choosing the size up front. Changing the shape means rebuilding on both sides; the reconciler refuses a mismatch rather than guessing.
- **Probabilistic set reconciliation** (Bloom filters, invertible Bloom lookup tables) can need fewer round trips, but decoding can fail and needs a fallback. Rejected for a path where every answer has to be checkable.
- **Version vectors** solve multi-writer conflicts this package does not have: it keeps a read replica of one authoritative server.
- **CloudKit or a sync SDK.** CloudKit's change tokens are a server-side change log run by Apple, and they need your data to live in CloudKit. This package is for a corpus on your own backend, served through any cache or CDN, with every byte checked on the device.

## Honest limits

- **One direction only.** The server is the source of truth; the replica follows it. There are no client writes, conflicts or merges.
- **The root's authenticity and freshness are your transport's job.** The package checks everything against the root but does not sign it and keeps no record of the last snapshot applied. Fetch `openSnapshot` from your origin over TLS (with pinning if your threat model needs it). If you sign snapshots instead, sign (snapshot id, root, shape, expiry) together, and have your `ReplicaSource` persist the highest snapshot id it has accepted from `openSnapshot` together with that snapshot's root, refuse any lower id, and accept an equal id only with the same root (ids strictly increase per corpus across server restarts, and stay the same while the corpus does not change; see `SnapshotHandle.id`): a signature over the root alone lets a cache replay an older, validly signed snapshot, and the replica would "converge" back to it.
- **The replica is only snapshot-consistent after `.converged`.** Between passes, and after a partial, refused or restarted pass, the store can hold records from two snapshots: deletes are applied before payloads are fetched, and upserts go in key order. For retrieval this matters: after a partial pass, some chunks of a re-embedded article can carry vectors from the new model and some from the old, and vectors from two models are not comparable. Query only after `.converged`, or key a document's chunks so they change together. Each store batch is atomic; the pass as a whole is not.
- **A source that keeps serving one bad answer stops progress.** Payloads are fetched in key byte order and the walk always starts at the root, so if a cache edge keeps returning the same bad hash, listing or payload, every pass refuses it at the same point and no later key is ever fetched. The source is not told which answer failed: catch `ReconcileError.integrityFailure` or `.protocolViolation` in the app, switch your `ReplicaSource` to origin-only (cache-bypass) requests, and run another pass, as in the snippet above.
- **The untrusted path can also fake an expired snapshot.** If a CDN-served `nodeHashes`, `bucketEntries` or `payloads` call answers as if the snapshot were gone (a 404 your client maps to `snapshotExpired`), each fake costs a full re-walk, and after `maxRestarts` the pass throws `snapshotChurn`. Treat `snapshotChurn` like an integrity failure (a single churn already means `maxRestarts` + 1 expiries in one pass): switch the source to origin-only requests, as in the snippet above.
- **Integrity, not confidentiality.** Anything served through a cache or CDN can be read by it: payload text and vectors, and which buckets and keys a device asks for. Encrypt payloads end to end, or keep private and per-user corpora on authenticated paths that are not shared.
- **No timeouts and no cancel API.** A source call that never returns holds the pass, and every later `reconcile()` joins it. Your `ReplicaSource` must time out its own requests. On iOS this also means a pass cannot honour a `BGTask` expiration handler or app suspension by itself. `maxRecordsPerPass` bounds only the payloads, not the walk (see Design decisions), so a pass with a large outstanding difference may not fit a background window however small the budget; use a bulk snapshot for large differences, and treat a pass that was cut short like a partial one.
- **A failed pass reports no cost.** When a pass throws (`snapshotChurn`, `integrityFailure`, `protocolViolation`, a store error), its report is lost: the requests and bytes it spent, including batches it applied before failing, are not returned. Count bytes in your `ReplicaSource` if you need a cellular budget.
- **The untrusted path controls response sizes.** `maxRecordsPerPass` bounds how many payloads are fetched, not how big they are, and a bucket listing can be long. A bad edge can make the replica hash a lot before it refuses the answer; cap response sizes in your `ReplicaSource`.
- **One reconciler per store.** Two reconcilers over the same store keep separate trees and would undo each other's view of it.
- **No wire format or server ships.** `ReplicaSource` is a protocol; you write the network client and the server endpoints. `InMemoryReplicaSource` shows what the server must do, but it copies the whole corpus for every retained snapshot, which a real server would replace with persisted snapshots, and its snapshot ids restart at 1 in every instance; a real server must persist the id so it keeps increasing across restarts.
- **Your store must apply batches atomically.** The reconciler updates its tree only after `apply` returns. A store that reports success for a write it dropped is not noticed by the running reconciler; a reconciler opened afterwards rebuilds its tree from what the store really holds and repairs the gap (tested), provided `loadDigests()` returns digests of the bytes actually stored rather than a digest column written separately.
- **Cancelling a caller does not cancel the pass.** The shared pass runs to completion (tested with a source that stops a cancelled pass), so a caller that joins it never receives a cancellation error caused by another caller. A caller that joins a running pass gets that pass's result, which does not include server writes made after its snapshot; call again for those.
- **`metadataBytes` is an estimate** (32 bytes per hash, key length + 32 per listed entry), not a measurement of any wire format.
- **SHA-256 collisions are assumed not to happen.**
- **The sample corpus is synthetic**: generated text and random bytes standing in for embedding vectors, not output of a real embedding model.
- **Not yet used in a shipping app.** The figures here come from the tests and the demo's synthetic corpus.
- iOS 17 and macOS 14 or later. The tests run on macOS; CI also builds both modules for the iOS Simulator, and the demo app ran on an iOS Simulator. Nothing has run on a physical device.

## Verification

- CI runs three jobs on every push to `main` (see the [Actions tab](https://github.com/rajatslakhina/anti-entropy-sync-kit/actions)): `swift build` and `swift test` with warnings as errors on the newest macOS runner; a build of both modules for the iOS Simulator; and the same build, tests and iOS build with Xcode 16 on a macOS 15 runner, the oldest toolchain this README claims.
- 85 XCTest tests cover the tree's boundaries and golden hash vectors, convergence and exact request counts, budgets at and around the limit, snapshot expiry and churn, twelve kinds of lying or broken server answer, store failures, and concurrent callers. Tests that wait for a concurrent event (a pass reaching the server, a caller joining it) bound that wait, so a broken implementation fails there instead of hanging.
- `scripts/mutation-test.py` applies 83 deliberate bugs (flipped comparisons, removed checks, wrong domain bytes, broken clamps) one at a time and requires the suite to fail on every one. Each mutant is built first; one that does not compile is reported as BUILD-FAIL and fails the run, so it never counts as a kill. It runs locally, not in CI (it takes several minutes; mutants cover both modules). Each release's notes give its result for that tag.
- The demo app was run on an iOS Simulator for each scenario, with screenshots in the [demo repository](https://github.com/rajatslakhina/anti-entropy-sync-kit-demo-app).

## License

MIT
