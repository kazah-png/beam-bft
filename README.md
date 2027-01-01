# BEAM-BFT

![BEAM-BFT logo](assets/beam_bft_logo.svg)

**Byzantine Fault-Tolerant Consensus & Deterministic Chaos Verifier** on the Erlang
virtual machine — a self-contained BFT State Machine Replication engine and
Delta-State CRDT store written in **Elixir / OTP**, with **zero external
consensus or database libraries**.

- **BFT Consensus** — full 3-phase Tendermint/PBFT-style protocol with
  `N = 3f + 1` validators tolerating up to `f` arbitrary Byzantine nodes
  (equivocating proposals, double votes, dropped messages).
- **Delta-State CRDTs** — Add-Wins OR-Set, PN-Counter, G-Counter, EW-Set,
  LWW-Register, MV-Register, LWW-Map and OR-Map, all verified as
  join-semilattices, for conflict-free edge reads. LWW registers use logical
  timestamps, not replica-name priority or wall-clock time; the per-key
  registers in LWW-Map and OR-Map inherit that ordering. `LWWRegister.fetch/1`
  distinguishes an unwritten register from a winning `nil`;
  `LWWMap.fetch/2` and `ORMap.fetch/2` distinguish an absent key from a
  stored `nil` without changing the existing read APIs. OR-Map supports
  observed clearing without losing concurrent puts.
- **Crash recovery** — replay the CRC32 write-ahead log to rebuild committed
  state deterministically (the OTP cluster persists per-node WALs via `wal_dir`
  and auto-recovers on restart).
- **Real TCP transport** — `BeamBft.Network.TCPTransport` carries consensus
  envelopes as length-prefixed frames over `gen_tcp`; `TCPValidator` wires the
  BFT protocol onto it and `TCPCluster` runs the **full three-phase consensus
  over TCP** (all honest validators commit identical state), while staying
  **resilient to deterministic message loss** (`:drop_prob`/`:seed`): lost
  deliveries are recovered via round escalation without losing convergence.
- **Deterministic Chaos Simulator** — asymmetric partitions, packet drops,
  reordering, and Byzantine equivocation, all seed-reproducible.
- **Deterministic benchmark** — `mix beam_bft.benchmark` reports heights/
  ops/latency/throughput and detected equivocation across fault scenarios;
  `Benchmark.compare_engine_tcp/3` shows the pure `Engine` and the TCP
  `TCPCluster` converge to the identical committed payload (same transaction
  stream and final state roots).
- **Linearizability Verifier** — Wing & Gong / Knossos-style checker proving
  zero split-brain under `write`/`read`/`cas` concurrency.

Everything builds on the Erlang/OTP built-ins (`:crypto`, `:rand`,
`GenServer`, `DynamicSupervisor`, `Registry`). No Hex dependencies.

---

## Quick start

```bash
mix compile --warnings-as-errors       # clean compile
mix format --check-formatted           # formatting gate
mix test                               # full deterministic chaos + verifier suite
mix beam_bft.demo                     # live round trace, equivocation, linearizability
mix beam_bft.benchmark                # deterministic convergence benchmark
mix beam_bft.visualize                # regenerate README SVG diagrams from live data
mix run -e "BeamBft.demo()"            # ... or through the public API
```

## The safety core — quorum intersection

With `N = 3f + 1` validators the protocol requires **any** decisive vote to gather
a quorum of

```
q(N) = floor(2N / 3) + 1 = 2f + 1
```

The decisive fact that makes BFT consensus safe, proved in
[docs/CONSENSUS_SAFETY.md](docs/CONSENSUS_SAFETY.md), is that any two quorums
`Q_1` and `Q_2` necessarily intersect:

```
|Q_1 ∩ Q_2| ≥ |Q_1| + |Q_2| − N = 2(2f+1) − (3f+1) = f + 1 ≥ 1
```

Because at most `f` of the `2f + 1` members of a quorum are Byzantine, the
intersection always contains an **honest** validator. Since an honest validator
signs at most one message per `(height, round)` and signatures are
cryptographically unforgeable, **at most one block can ever be committed at a
given height** — no two honest validators can split into conflicting views.

### Validator state machine

```
      ┌─────────────────────────────────────────────────────────────┐
      │                        Validator (OTP GenServer)             │
      │                                                              │
      │  ┌──────────┐   propose   ┌─────────┐  +2/3 prevotes  ┌────┐ │
      │  │ :new_height │──────────▶│ :propose │──(polka)──────▶│:prevote│
      │  └────▲─────┘             └─────────┘                  └─────┘
      │       │                     │  2f+1 prevotes               │  precommit
      │       │                     ▼                              ▼
      │       │                 lock value ───────────────▶  ┌──────────┐
      │       │                                                  │ :precommit │
      │       │ commit (+2/3 precommits, WAL, SMR)               └─────┬────┘
      │       └───────────────────────────────────────────────────────┘
      └─────────────────────────────────────────────────────────────────┘
         proposer(h, r) = (h + r) mod N      q(N) = floor(2N/3) + 1
```

Proposer selection is round-robin `proposer(h, r) = (h + r) mod N`; rounds time
out with **exponential escalation** so liveness resumes when a partition heals.

## Visual demo

### Three-phase consensus

![Three-phase BFT consensus](assets/diagram_consensus.svg)

The 3-phase loop (`propose → prevote → precommit → commit`) that every validator
runs each height, over `N = 3f + 1` nodes with a `2f + 1` quorum.

### Quorum intersection (safety)

![Quorum intersection](assets/diagram_quorum.svg)

Any two quorums of size `2f + 1` always overlap in at least `f + 1` validators, so
the intersection is guaranteed to contain an honest node — the root of BEAM-BFT's
proof of safety.

### Deterministic convergence benchmark

![Deterministic benchmark](assets/chart_benchmark.svg)

Seed-reproducible results from `mix beam_bft.benchmark`. Honest clusters commit
at one round per height; Byzantine equivocation adds rounds/latency and produces
provable `EquivocationEvidence`.

All three diagrams above are **generated from live data** by
`BeamBft.Visualizer` (`mix beam_bft.visualize`), so the README images stay in
sync with the code instead of being hand-maintained.

## Project layout

```
beam-bft/
├── lib/beam_bft.ex                     # Public API + demo
├── lib/beam_bft/application.ex         # OTP supervision (DynamicSupervisor, Registry)
├── lib/beam_bft/crypto/auth.ex         # Ed25519 signing, Merkle hashing (:crypto)
├── lib/beam_bft/consensus/
│   ├── block.ex                        # Block, Transaction, Proposal, Prevote, Precommit
│   ├── quorum.ex                       # 2f+1 quorum certs & equivocation detection
│   ├── wal.ex                          # CRC32 write-ahead log
│   ├── validator.ex                    # pure BFT state machine (locking rules)
│   ├── validator_server.ex             # OTP GenServer host for a validator
│   ├── tcp_validator.ex                # validator over the real TCP transport
│   ├── tcp_cluster.ex                  # full consensus over the TCP transport
│   ├── engine.ex                       # deterministic discrete-event driver
│   └── cluster.ex                      # live OTP cluster coordinator
├── lib/beam_bft/state/
│   ├── kv_machine.ex                   # deterministic replicated KV + CAS
│   └── delta_crdt.ex                   # 8 CRDTs + causal DotContext
├── lib/beam_bft/network/
│   ├── transport.ex                    # transport behaviour
│   ├── chaos_router.ex                 # seedable partition/drop/reorder/equivocation
│   └── tcp_transport.ex               # real TCP transport (length-prefixed frames)
├── lib/beam_bft/verifier/linearizability.ex
├── lib/beam_bft/visualizer.ex              # generates README SVG diagrams from live data
├── lib/mix/tasks/beam_bft.visualize.ex    # mix beam_bft.visualize
├── test/
│   ├── crdt_semilattice_test.exs       # commutativity/associativity/idempotency
│   ├── bft_consensus_test.exs          # 4-node (f=1) & 7-node (f=2) equivocation
│   └── chaos_linearizability_test.exs  # 20-client concurrency under partitions
└── docs/
    ├── CONSENSUS_SAFETY.md             # formal safety proof (quorum intersection)
    └── CHAOS_TESTING.md                # simulator & linearizability verification
```

## Verification highlights

- **500 randomized histories** per CRDT check the join-semilattice laws
  (commutativity, associativity, idempotency). For `MVRegister`, three
  single-writer replicas exchange saved snapshots in random order, including
  stale states. A write replaces all previously observed values, including
  those from other replicas, while unobserved concurrent writes survive.
  Tests verify that late delivery never revives a superseded value.
- **Observed register clearing** with `MVRegister.clear/1` empties the
  live set but preserves the causal context, so delayed snapshots cannot
  resurrect observed writes and unseen concurrent writes survive (even
  with identical payloads). Five regressions compare 500 three-writer
  histories (30,000 events) to an independent write/discard ledger,
  including exact term identities and re-insertion without recycled dots.
- **Causal remove-wins sets** with `RWSet` use an independent multi-value
  register per element. A remove (even of an unseen element) wins against
  concurrent adds; an add that observes every outstanding remove restores
  membership. Late snapshots do not revive superseded marks. Five
  regressions compare 500 three-writer histories (30,000 events) to a flat
  mark/discard ledger with exact term keys and delayed delivery. For
  concurrent add-wins semantics the existing `AWORSet` is unchanged.
- **Remove-wins clearing** with `RWSet.clear(set, replica)` writes a
  fresh remove mark at every known key, even already absent keys with
  history. Concurrent add marks at those keys lose; wholly unseen keys
  remain independent. Later adds that observe all clear marks restore
  membership. Four regressions include 500 additional three-writer
  histories (30,000 events), exact term identities and stale snapshots;
  no state representation or join changes.
- **Observed set clearing** in `AWORSet.clear/1` removes only locally
  observed additions, retaining the causal history so delayed snapshots
  cannot bring them back and concurrent additions still win. Removing
  unseen elements creates no empty tombstones. An independent flat
  event ledger checks 500 three-writer histories with delayed snapshots,
  exact term identities, repeated clears and re-insertion.
- **Weighted counters** accept nonnegative integer amounts in the
  G-Counter and PN-Counter, with zero a no-op. A nonzero PN update emits
  one causal dot regardless of its quantity; 500 valid three-writer
  histories check exact buckets, values and causal contexts against an
  independent event ledger.
- **`N=4` (f=1)** and **`N=7` (f=2)** clusters each tolerate an equivocating
  Byzantine proposer: all honest validators commit the *identical* block
  hash-sequence and `state_root`.
- **20 concurrent clients** run `write`/`read`/`cas`/`increment` while the
  `ChaosRouter` partitions and heals the cluster; `Linearizability.check/2`
  returns `:ok` (no stale reads or lost updates). A crafted stale-read history is
  correctly rejected, proving the checker can also *detect* split-brain.

## Running & demo

```bash
mix run -e "BeamBft.demo()"
```

The demo boots a 4-validator cluster with one equivocating Byzantine proposer
under a chaotic router, prints the committed consensus rounds, the detected
equivocation evidence, and the linearizability verdict.

Run it with either `mix beam_bft.demo` or `mix run -e "BeamBft.demo()"`.

## Documentación en español

Informe técnico completo (arquitectura, prueba de seguridad por intersección de
quorums, CRDTs, caos, linearizabilidad): [docs/INFORME_TECNICO.md](docs/INFORME_TECNICO.md).

## License

MIT — see [LICENSE](LICENSE).
