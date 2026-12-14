defmodule BeamBft.Consensus.TCPClusterTest do
  @moduledoc """
  Full three-phase consensus executed over the real TCP transport: an
  `N = 4` (f = 1) cluster of `TCPValidator` nodes commits every height with
  identical state across all honest validators, reproducibly.
  """
  use ExUnit.Case, async: false

  alias BeamBft.Consensus.{TCPCluster, TCPValidator, Validator}
  alias BeamBft.TestSupport

  test "full consensus rounds over real TCP commit identical state across honest validators" do
    n = 4
    res = TCPCluster.run(n, TestSupport.mempool(3))

    assert length(res.log) == 3

    logs =
      Enum.map(0..(n - 1), fn i ->
        res.nodes[i] |> TCPValidator.state() |> Validator.committed_log()
      end)

    hash_seqs = Enum.map(logs, fn log -> Enum.map(log, & &1.hash) end)
    assert Enum.uniq(hash_seqs) |> length() == 1
    assert length(hd(logs)) == 3
  end

  test "every validator advances past all committed heights" do
    n = 4
    res = TCPCluster.run(n, TestSupport.mempool(2))

    heights =
      Enum.map(0..(n - 1), fn i ->
        res.nodes[i] |> TCPValidator.state() |> Validator.height()
      end)

    assert Enum.uniq(heights) == [3]
  end

  test "TCP consensus converges to the same payload for a fixed setup" do
    # Over the real transport the exact round/proposer of a committed block can
    # vary with delivery timing, so we assert convergence on the *payload*: the
    # ordered transaction stream and final state roots are identical across two
    # independent runs. (Round-level bit-for-bit determinism only holds on the
    # pure `Engine` / `ChaosRouter`.)
    a = TCPCluster.run(4, TestSupport.mempool(2))
    b = TCPCluster.run(4, TestSupport.mempool(2))

    assert Enum.map(a.log, fn blk -> {blk.height, blk.state_root} end) ==
             Enum.map(b.log, fn blk -> {blk.height, blk.state_root} end)

    assert Enum.map(a.log, &Enum.map(&1.transactions, fn tx -> tx.id end)) ==
             Enum.map(b.log, &Enum.map(&1.transactions, fn tx -> tx.id end))
  end

  test "committed history over real TCP is linearizable" do
    alias BeamBft.Verifier.{KVSpec, Linearizability}

    res = TCPCluster.run(4, TestSupport.mempool(4))

    # The full concurrent op history produced by real-TCP consensus admits a
    # sequential linearization — the deployment path is linearizable, not just
    # the deterministic simulator.
    assert Linearizability.linearizable?(res.history, KVSpec)
  end

  test "recovers (liveness) and converges under deterministic TCP message loss" do
    workload = TestSupport.mempool(3)

    clean = TCPCluster.run(4, workload, max_rounds: 24)

    # A lossy (but deterministic) mesh: each directed link has a 15% drop rate.
    # The protocol must escalate rounds and still commit the same ordered stream.
    lossy = TCPCluster.run(4, workload, drop_prob: 0.15, seed: 11, max_rounds: 96)

    # Every height commits (liveness), and the committed payload — the ordered
    # transaction stream and the final state root — is identical to the lossless
    # run (safety). Round/proposer may differ because a lost delivery is retried
    # in a later round by a different proposer.
    assert length(lossy.log) == length(clean.log)

    txs = fn log -> Enum.map(log, fn b -> Enum.map(b.transactions, & &1.id) end) end
    assert txs.(lossy.log) == txs.(clean.log)

    roots = fn log -> Enum.map(log, fn b -> b.state_root end) end
    assert roots.(lossy.log) == roots.(clean.log)

    committed =
      Enum.map(0..3, fn i ->
        lossy.nodes[i]
        |> TCPValidator.state()
        |> Validator.committed_log()
        |> Enum.map(fn b -> b.height end)
      end)

    assert Enum.uniq(committed) == [Enum.map(clean.log, fn b -> b.height end)]
  end
end
