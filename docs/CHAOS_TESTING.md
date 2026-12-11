# BEAM-BFT — Deterministic Chaos Simulation & Linearizability Verification

This document describes the deterministic network simulator and the automated
linearizability checker used to argue **zero split-brain** and **strict
serializability** under adversarial conditions.

## 1. Deterministic discrete-event chaos (`BeamBft.Network.ChaosRouter`)

Unlike a live mesh, every delivery decision in the test harness is a **pure
function of a seed**. `ChaosRouter` models, reproducibly:

| Fault            | Mechanism                                                     |
| ---------------- | ------------------------------------------------------------- |
| Asymmetric partition | Validators grouped into disjoint `partition` sets; messages crossing groups are dropped (`isolated?/3`). |
| Packet drops     | `drop_prob`; each `(from, to, phase)` derives a deterministic sub-seed and drops below threshold (`drop?/4`). |
| Packet reordering| `shuffle/3` permutes delivery order via a seeded Fisher–Yates. |
| Byzantine equivocation | A compromised proposer signs two conflicting blocks `B_A`/`B_B` for the same `(height, round)` and delivers both to honest validators (engine `equivocate/4`). |

Because the sub-seed only depends on `(seed, from, to, phase)`, the *entire*
chaotic run — partitions healing, drops, equivocation — is bit-for-bit
reproducible (`BeamBftTest` asserts two runs with the same seed are identical).

## 2. The linearizability checker (`BeamBft.Verifier.Linearizability`)

This is an implementation of the Wing & Gong (1990) algorithm as popularized by
Kyle Kingsbury's **Knossos**. It takes a concurrent operation history and searches
for a single sequential order.

### Input

Either raw events

```elixir
{:invoke, client, op, args, time}
{:ok,    client, res,  time}
```

or a list of operation maps `%{client, op, args, res, start, end}` (the form
`BeamBft.Consensus.Engine` records). Incomplete operations (invoked but never
answered) are dropped, as linearizability permits omitting crashed calls.

### The search

1. Build the realtime **partial order**: `end(a) < start(b)` forces `a` before
   `b`; additionally, a client's operations must appear in submission (FIFO) order.
2. Enumerate linear extensions of that partial order by DFS. An operation may be
   placed only when all its required predecessors are placed.
3. For each candidate, apply the sequential `Spec` (the KV model); the
   linearization is accepted only if it reproduces the result each client
   actually observed.
4. **Memoization** on `(set of placed operations, resulting model state)` prunes
   the search: two orders reaching the same placed-set and state are identical
   for the future, so each equivalence class is explored once.

If any valid order exists, the history is **linearizable** (`:ok`) — a single
sequential order explains every concurrent observable result. If none exists, the
history admits a contradiction such as a *stale read*, a *lost update*, or a
broken compare-and-swap — the signature of a split-brain.

### Why a linearized order implies no split-brain

Linearizability is exactly the guarantee that all replicas behave as a single,
atomic shared object. If a committed history were *not* linearizable, then two
clients could observe outcomes impossible under any single sequential execution —
i.e. the cluster would have committed two incompatible views of state. The
verifier therefore turns "no split-brain" into a decidable search problem.

## 3. What the deterministic chaos suite verifies

### `test/crdt_semilattice_test.exs`
500 randomized causal histories per CRDT prove `DeltaCRDT.join/2` is
commutative, associative and idempotent (a join-semilattice), plus explicit
add-wins and PN-counter value semantics.

### `test/bft_consensus_test.exs`
- `N=4, f=1` and `N=7, f=2` clusters where `f` validators equivocate with
  conflicting proposals; asserts **all honest validators** commit identical block
  hash-sequences and state-roots.
- Quorum math: `quorum_size`, `fault_tolerance`, `minimum_intersection`.
- An **OTP GenServer cluster** (`DynamicSupervisor` + `Registry`) commits
  identically and exposes linearizable state through the supervised processes.

### `test/chaos_linearizability_test.exs`
- 20 concurrent clients issue `write`/`read`/`cas`/`increment` while the router
  applies an asymmetric partition (`{0,1,2}` vs `{3}`) and a packet-dropped
  (`drop_prob = 0.1`) network. In both cases the committed history is verified
  **linearizable**.
- The checker's **negative control**: a crafted stale-read history (a client
  reads a value written only *after* its own read completed) is correctly
  rejected as `{:error, :no_linearizable_order}`.

## 4. Reproducibility

Test outputs (committed logs, state roots, evidence, linearization verdicts) are
a pure function of the chosen seeds; the same input always yields the same result.
This makes the full chaos+linearizability verification a deterministic, auditable
artifact rather than a flaky integration test.
