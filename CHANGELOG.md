# Changelog

All notable changes to BEAM-BFT are documented here.

## [Unreleased]
### Added
- `RWSet.clear/2` writes one fresh causal remove mark at every known
  key, including absent keys with retained history. Concurrent adds
  at those keys lose, while wholly unseen keys remain independent.
  Repeated clears allocate new marks, and later observed adds restore
  membership. Four regressions include 500 three-writer histories
  (30,000 events) checked against an independent event/discard ledger;
  representation and join remain unchanged.
- `RWSet` implements a causal remove-wins set using one multi-value
  register per element. Unseen removals mask concurrent additions,
  while an add observing every outstanding remove restores membership.
  Five regressions compare 500 three-writer histories (30,000 events)
  to an independent mark/discard ledger and verify exact keys, stale
  snapshots and generic join. Existing CRDT representations are unchanged.
- `MVRegister.clear/1` discards every observed live value while retaining
  the causal context and leaving concurrent unseen writes intact. Five
  regressions include 500 three-writer histories (30,000 events) against
  a flat write/discard ledger, stale snapshots, equal payloads, exact
  numeric identities and re-insertion. No new state fields or join changes.
- `LWWRegister.fetch/1` and `LWWMap.fetch/2` return
  `{:ok, value}` (including nil and false) or `:error` for unwritten
  registers and absent keys. Legacy `value/1` and `get/2` retain their
  results. Five regressions include 500 three-writer histories
  (30,000 events), exact term keys, concurrent ties, and delayed
  snapshots checked against an independent per-key winning-value model.
  No state representation or join changes.
- `ORMap.clear/1` removes locally observed puts at every known key
  without resetting register histories. `ORMap.fetch/2` distinguishes a
  live `nil` payload from an absent key; `get/2` retains its existing
  behavior. Six OR-Map regressions include 500 three-writer histories
  (30,000 events), whole-map clears, delayed snapshots, and distinct
  integer and float keys. The state representation and join are unchanged.
- `AWORSet.clear/1` tombstones all locally observed add dots while
  retaining causal history and concurrent additions. Four regressions
  compare 500 valid three-writer histories (30,000 events) to a flat
  add/remove ledger, including stale snapshots, re-insertion and exact
  term identities. Existing state fields and join remain unchanged.
- `GCounter.increment/3`, `PNCounter.increment/3` and
  `PNCounter.decrement/3` accept nonnegative integer amounts without
  repeating unit updates. Zero leaves the entire state unchanged and
  invalid amounts are rejected. Each nonzero PN update allocates one
  causal dot; the counter representations and unit APIs are unchanged.
  Four tests include 500 single-writer histories with delayed snapshots
  compared to an independent event ledger.
- Visual SVG diagrams (assets/) shown in the README: the three-phase consensus
  loop, the quorum-intersection safety argument, and the deterministic
  convergence benchmark chart.
- `BeamBft.Visualizer` + `mix beam_bft.visualize`: the README diagrams are now
  **generated from live data** (validator count / quorum math / actual benchmark
  run) instead of hand-maintained, so images stay in sync with the code.

### Fixed
- `AWORSet.remove/2` no longer inserts an empty tombstone for an
  unseen element. A remove of 1,024 unseen elements leaves a new
  set unchanged; legacy empty tombstones are retained on merge.
- `DeltaCRDT.ORMap`: a removal now records the put dots observed at that
  key instead of a bare key mark. Last-write-wins resolution considers
  only live observations: concurrent unseen puts survive, removed
  higher-clock values cannot win again, and stale removes cannot erase
  a re-insertion. Four regressions include 500 valid three-writer
  histories (30,000 events) checked against an independent event ledger.
  The public functions are unchanged; old serialized key-mark structs
  have no migration. The legacy `EWSet` helper is documented as a
  non-inflationary element-mark set, not a replicated observed-remove set.
- `DeltaCRDT.LWWRegister`: order writes by a Lamport logical timestamp
  before breaking concurrent ties by replica identity. A write after an
  observed write from another replica now wins even when its actor sorts
  lower. The clock joins by maximum and observations by union; LWW-Map
  and OR-Map inherit the fix. Four regressions include 500 three-writer
  histories with delayed snapshots and an independent winner model.
  The internal register representation now includes each write's timestamp
  and the maximum logical clock; no migration of old serialized register
  structs is provided.
- `DeltaCRDT.MVRegister`: a write replaces all causally observed values, not
  only earlier writes by its own replica. The causal context records removed
  dots so stale snapshots cannot reintroduce them. Concurrent unseen writes
  still survive. Tests exercise delayed snapshot delivery and the semilattice
  laws over 500 valid three-replica histories.

## [0.1.10] - 2026
### Added
- `TCPCluster` resilience to deterministic message loss: `run/3` accepts
  `:drop_prob` + `:seed` to model permanently lossy directed links over the real
  TCP transport. The protocol recovers liveness via round escalation and commits
  the identical ordered transaction stream and state roots as the lossless run.
- Automated `TCPClusterTest` proving liveness + convergence under a 15 % lossy
  mesh (every validator ends at the same committed height set).
- `TCPClusterTest` now also proves that a TCP-committed concurrent history is
  **linearizable** (Wing & Gong / Knossos) — the linearizability guarantee holds
  on the real-TCP deployment path, not only on the deterministic simulator.

## [0.1.9] - 2026
### Added
- `DeltaCRDT.ORMap`: an observed-remove map of ``EWSet`` keys plus a
  ``LWWRegister`` per present key. ``put/4`` re-marks the key and writes its
  value; ``remove/2`` deletes it. The join composes the key set and the per-key
  registers, so it is a join-semilattice, verified over 500 randomized histories.

## [Unreleased] / 0.1.0
### Added
- Tendermint/PBFT-style 3-phase BFT consensus (`N = 3f + 1`, quorum `2f + 1`).
- Ed25519 (`:crypto`) signing, Merkle block hashing and equivocation evidence.
- Delta-state CRDTs: AWORSet and PN-Counter with causal `DotContext`.
- Deterministic discrete-event `ChaosRouter` (partitions, drops, reordering, Byzantine equivocation).
- Wing & Gong / Knossos linearizability checker with memoized backtracking search.
- CRC32 write-ahead log, deterministic KV/CAS state machine.
- OTP supervision tree, `DynamicSupervisor`, `Registry`.

## [0.1.8] - 2026
### Added
- `Benchmark.compare_engine_tcp/3`: cross-checks that the pure deterministic
  `Engine` and the real-TCP `TCPCluster` converge to the identical committed log.
- `TCPCluster` robustness: a lone emitter no longer drains a pointless timeout,
  and the `TCPValidator` drain margin is raised (stable under load).

## [0.1.7] - 2026
### Added
- `DeltaCRDT.LWWMap`: a compositional map over `LWWRegister` per key (per-key
  last-write-wins; merges independent keys), verified as a join-semilattice over
  500 randomized histories plus per-key semantics.

## [0.1.6] - 2026
### Added
- `BeamBft.Consensus.TCPCluster`: orchestrates **full three-phase consensus over
  the real TCP transport** — every proposal/prevote/precommit/commit is exchanged
  over sockets between `TCPValidator` nodes, and all honest validators commit
  identical state.

## [0.1.5] - 2026
### Added
- More delta-state CRDTs: `GCounter` (grow-only counter) and `EWSet`
  (observed-remove set), each verified as a join-semilattice over 500 randomized
  histories plus value and add/remove semantics.

## [0.1.4] - 2026
### Added
- `BeamBft.Benchmark`: deterministic convergence benchmark (`mix beam_bft.benchmark`)
  reporting heights committed, operations, latency (rounds per height), throughput
  (operations per round) and detected equivocation evidence across honest and
  Byzantine-fault (equivocation) scenarios.

## [0.1.3] - 2026
### Added
- `BeamBft.Network.TCPTransport`: real TCP transport for live clusters.
  Consensus envelopes are length-prefixed frames over `gen_tcp`; supports
  `deliver/2`, `broadcast/2`, `flush/1` and deterministic localhost tests.
- `BeamBft.Consensus.TCPValidator`: a validator that wires the BFT protocol onto
  the real TCP transport — peers connect over TCP and exchange signed consensus
  envelopes (`proposal`/`prevote`/`precommit`) that are applied to the state
  machine on `drain/1`. Includes bidirectional and forged-signature tests.
  Complements (and is cross-checked against) the deterministic `ChaosRouter`.

## [0.1.2] - 2026
### Added
- `LWWRegister` (Last-Write-Wins) and `MVRegister` (Multi-Value) CRDTs,
  backed by the causal `DotContext`, with join-semilattice verification.
- Crash recovery: `Validator.recover/2` and `Validator.recover_from_wal/1`
  deterministically rebuild the replicated state machine from the CRC32 WAL.
- OTP cluster durability: validators started with a `wal_dir` persist every
  committed block to per-node CRC32 WALs and automatically recover committed
  state on restart.

## [0.1.1] - 2026
### Added
- Published on GitHub (`kazah-png/beam-bft`).
- `mix beam_bft.demo` Mix task (in addition to `mix run -e "BeamBft.demo()"`).
- Robustness tests: crash-safe WAL (append/read/torn-tail truncation) and
  cryptographic/quorum verification (Ed25519 sign/verify, Merkle determinism,
  forged/short/distinct-validator quorum rejection).
