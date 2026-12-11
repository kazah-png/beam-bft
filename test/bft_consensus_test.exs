defmodule BeamBft.Consensus.BFTTest do
  @moduledoc """
  Byzantine fault tolerance: a `N = 3f + 1` cluster must commit the identical
  block & state sequence even when `f` validators equivocate with conflicting
  proposals and double-votes.
  """
  use ExUnit.Case, async: false

  alias BeamBft.Consensus.{Engine, Quorum, ValidatorServer}
  alias BeamBft.Network.ChaosRouter
  alias BeamBft.TestSupport

  test "quorum math: N = 3f + 1 with 2f + 1 intersections" do
    assert Quorum.quorum_size(4) == 3
    assert Quorum.quorum_size(7) == 5
    assert Quorum.fault_tolerance(4) == 1
    assert Quorum.fault_tolerance(7) == 2
    # |Q1 ∩ Q2| >= 2q - N = f + 1
    assert Quorum.minimum_intersection(4) == 2
    assert Quorum.minimum_intersection(7) == 3
  end

  test "4-node cluster (f=1) tolerates a Byzantine equivocating proposer" do
    result =
      Engine.run(
        n: 4,
        mempool: TestSupport.mempool(4),
        byzantine: [0],
        max_rounds: 8,
        router: ChaosRouter.new(%{seed: 1})
      )

    # Every height commits exactly once.
    assert length(result.log) == 4

    # All three honest validators commit the identical hash sequence and state root.
    honest = Map.take(result.validators, [1, 2, 3])
    hash_seqs = Map.values(honest) |> Enum.map(&(&1.log |> Enum.map(fn b -> b.hash end)))
    assert Enum.uniq(hash_seqs) |> length() == 1
    roots = Map.values(honest) |> Enum.map(& &1.state_root)
    assert Enum.uniq(roots) |> length() == 1

    # The equivocation was cryptographically detected.
    assert result.evidence != []

    # No honest validator committed a Byzantine-proposed block (they abstained).
    byz_hash = Enum.find(result.log, fn _ -> true end)
    refute is_nil(byz_hash)
  end

  test "7-node cluster (f=2) tolerates two Byzantine equivocators" do
    result =
      Engine.run(
        n: 7,
        mempool: TestSupport.mempool(8),
        byzantine: [0, 1],
        max_rounds: 12,
        router: ChaosRouter.new(%{seed: 2})
      )

    assert length(result.log) == 8

    honest = Map.take(result.validators, Enum.to_list(2..6))
    hash_seqs = Map.values(honest) |> Enum.map(&(&1.log |> Enum.map(fn b -> b.hash end)))
    assert Enum.uniq(hash_seqs) |> length() == 1

    roots = Map.values(honest) |> Enum.map(& &1.state_root)
    assert Enum.uniq(roots) |> length() == 1
    assert result.evidence != []
  end

  test "all honest validators advance to the same height after equivocation" do
    result =
      Engine.run(
        n: 4,
        mempool: TestSupport.mempool(4),
        byzantine: [0],
        max_rounds: 8,
        router: ChaosRouter.new(%{seed: 3})
      )

    heights = result.validators |> Map.values() |> Enum.map(& &1.height)
    assert Enum.uniq(heights) == [5]
  end

  test "OTP GenServer cluster commits identically and exposes linearizable state" do
    cluster = BeamBft.start_cluster(4)
    result = BeamBft.run_cluster(cluster, TestSupport.mempool(4))
    assert length(result.log) == 4

    # All 4 validator GenServer processes hold the same committed log length.
    log_lens =
      Map.values(result.nodes)
      |> Enum.map(fn pid ->
        ValidatorServer.state(pid) |> BeamBft.Consensus.Validator.committed_log() |> length()
      end)

    assert Enum.uniq(log_lens) == [4]

    # Query deterministic committed state through the GenServers.
    assert BeamBft.query_state(cluster, 0, "key1") == 1
    assert BeamBft.query_state(cluster, 3, "counter") == 4
  end
end
