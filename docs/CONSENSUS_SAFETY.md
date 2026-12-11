# BEAM-BFT — Formal Safety of the Consensus Protocol

This document gives the formal argument that **BEAM-BFT** provides *safety*
(no two honest validators commit conflicting state at the same height) under up
to `f` Byzantine faults, where `N = 3f + 1`.

## 1. Model & assumptions

- `N` validators, of which at most `f` are Byzantine (arbitrarily malicious:
  they may equivocate, send conflicting votes, drop or reorder messages).
- Every message is signed with an Ed25519 key (`BeamBft.Crypto.Auth`); a node can
  only cast votes on behalf of itself.
- Communication is asynchronous; the protocol relies on timeouts for liveness but
  correctness must never depend on timing.
- The required quorum for any decisive vote is

      q(N) = floor(2N / 3) + 1 = 2f + 1               (two-thirds + 1)

  implemented in `BeamBft.Consensus.Quorum.quorum_size/1` and enforced on every
  polka (prevotes) and commit (precommits) certificate.

## 2. Quorum intersection — the heart of safety

**Theorem (quorum intersection).** Any two valid quorums `Q_1, Q_2 ⊆ V` of size
`q(N) = 2f + 1` over a universe of `N = 3f + 1` validators have a non-empty
intersection of size at least `f + 1 ≥ 1`.

*Proof.* By inclusion–exclusion, for any two subsets `Q_1, Q_2`:

    |Q_1 ∩ Q_2| >= |Q_1| + |Q_2| − N
                 = (2f + 1) + (2f + 1) − (3f + 1)
                 = 4f + 2 − 3f − 1
                 = f + 1
                 >= 1                                      (since f >= 0)

Since `f + 1 ≥ 1`, **every two quorums share at least one honest validator.**
`Quorum.minimum_intersection/1` returns exactly this value and is asserted by the
test-suite:

    n=4 (f=1):  q=3, intersection = 2 · 3 − 4 = 2 = f + 1
    n=7 (f=2):  q=5, intersection = 2 · 5 − 7 = 3 = f + 1

More generally `check_intersection` guarantees the shared validator is honest: a
quorum of size `2f + 1` contains at most `f` Byzantine members, so at least
`(2f + 1) − f = f + 1` members of *any* quorum are honest. ✷

## 3. At most one block commits per height

Assume, for contradiction, that two *different* blocks `B ≠ B'` both obtain a
commit certificate at the same height. A commit certificate is `2f + 1` distinct
valid precommit signatures for a block hash. By §2 the certificate sets
`Q_B` and `Q_{B'}` share at least one honest validator `v`. An honest validator
signs **at most one** precommit per `(height, round)`, and its signatures are
cryptographically unforgeable, so `v` cannot be part of both `Q_B` and `Q_{B'}`
for different hashes at the same height. Contradiction. Hence at most one block
is committed at any height.

The same argument applies at the polka (precommit) phase: a validator only
locks/prevotes for a value once it observes a valid `2f + 1` polka, and locking
follows Tendermint's rules (§4), guaranteeing that once some honest validator has
committed `B` it will never vote for a conflicting `B'` in a later round of the
same height.

## 4. Tendermint-style locking rules (`BeamBft.Consensus.Validator`)

The validator state machine tracks `lockedValue` / `lockedRound` and
`validValue` / `validRound`:

- A validator **prevotes** its `lockedValue` whenever it is locked, unless a newer
  valid round with a different value has been observed (in which case the switch
  is safe because that value carried a `2f + 1` polka).
- A validator **precommits** a value `B` only when it has observed a `2f + 1`
  polka for `B` at `(height, round)`; at that moment it locks on `B` at `round`.
- A value is committed only when a `2f + 1` precommit certificate exists.

Because the quorum-intersection property (§2) guarantees that the two `2f + 1`
sets used at any two points of the same height meet in a single honest validator,
and honest validators obey the locking rules above, two different values cannot
both become "safe to precommit / commit". This is the classic PBFT/Tendermint
safety argument, restated for a rotating-primary synchronous driver.

## 5. Byzantine equivocation detection

A Byzantine validator that signs two conflicting messages for the same
`(height, round, kind)` leaves an immutable, cryptographically verifiable
`EquivocationEvidence` (both messages carry its Ed25519 signature). Honest
validators:

1. verify every signature (`Auth.verify?/3`),
2. deduplicate votes per `(kind, voter, height, round)`,
3. on observing a conflict, `slash` the equivocator: record the evidence, flag
   the node, and **abstain** for the current round.

Equivocation therefore cannot inflate a quorum (the first vote is counted, the
second is rejected) — a Byzantine voter is worth **at most one** vote in any
single honest view, which the intersection proof (§2, §3) already accounts for.

## 6. Determinism & state-root consensus

Every committed block is deterministic: applying its transactions to the replicated
`KVMachine` yields a canonical `state_root` (`KVMachine.state_root/1`). Because all
honest validators commit the *same* block (§3) at each height and the state
machine is a pure function, they independently derive identical `state_root`
values. The test-suite asserts equal hash-sequences and state-roots across all
honest validators even in the presence of `f` equivocating proposers.

## 7. Liveness note

Liveness (progress) is provided by exponential round-timeout escalation and
round-robin proposer rotation. For a height, proposer selection cycles through
all `N` validators (`proposer(h, r) = (h + r) mod N`), so within at most `N`
rounds an honest proposer who can reach a quorum is selected; once the network
heals after a partition, consensus resumes. Safety never depends on liveness
assumptions.
