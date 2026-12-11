# Changelog

All notable changes to BEAM-BFT are documented here.

## [Unreleased] / 0.1.0
### Added
- Tendermint/PBFT-style 3-phase BFT consensus (`N = 3f + 1`, quorum `2f + 1`).
- Ed25519 (`:crypto`) signing, Merkle block hashing and equivocation evidence.
- Delta-state CRDTs: AWORSet and PN-Counter with causal `DotContext`.
- Deterministic discrete-event `ChaosRouter` (partitions, drops, reordering, Byzantine equivocation).
- Wing & Gong / Knossos linearizability checker with memoized backtracking search.
- CRC32 write-ahead log, deterministic KV/CAS state machine.
- OTP supervision tree, `DynamicSupervisor`, `Registry`, `:telemetry`.
