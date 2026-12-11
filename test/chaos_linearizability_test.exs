defmodule BeamBft.Chaos.LinearizabilityTest do
  @moduledoc """
  Deterministic chaos: 20 concurrent clients drive `write`/`read`/`cas`/`increment`
  operations while the network is partitioned, dropped and healed. The committed
  operation history must remain linearizable (zero stale reads / lost updates),
  as verified by the Wing & Gong / Knossos checker.
  """
  use ExUnit.Case, async: false

  alias BeamBft.Consensus.{Block, Engine}
  alias BeamBft.Network.ChaosRouter
  alias BeamBft.TestSupport
  alias BeamBft.Verifier.{KVSpec, Linearizability}

  @nclients 20
  @per_client 3

  defp workload do
    :rand.seed(:exsss, {11, 22, 33})

    for c <- 0..(@nclients - 1), j <- 0..(@per_client - 1) do
      key = "k#{rem(c * 3 + j, 5)}"
      kind = rem(c + j, 4)

      {op, args} =
        case kind do
          0 -> {:write, {key, c * 100 + j}}
          1 -> {:read, {key}}
          2 -> {:cas, {key, rem(c + j, 3), rem(c + j, 3) + 1}}
          _ -> {:increment, {key}}
        end

      %Block.Transaction{
        id: "c#{c}-#{j}",
        client: :"client_#{c}",
        op: op,
        args: args,
        nonce: 0,
        timestamp: c * @per_client + j
      }
    end
  end

  defp chunked_mempool do
    TestSupport.chunk_mempool(workload(), @per_client * 10)
  end

  # Isolates validator 3 from the other three so the `2f + 1` quorum lives in {0,1,2}.
  defp partitioned_router do
    ChaosRouter.new(%{
      seed: 99,
      partition: [MapSet.new([0, 1, 2]), MapSet.new([3])],
      drop_prob: 0.0
    })
  end

  defp healed_router do
    ChaosRouter.new(%{seed: 99, drop_prob: 0.1})
  end

  test "concurrent client history is linearizable under an asymmetric partition" do
    result =
      Engine.run(n: 4, mempool: chunked_mempool(), router: partitioned_router(), max_rounds: 12)

    assert length(result.log) == map_size(chunked_mempool())
    assert length(result.history) == @nclients * @per_client
    assert Linearizability.check(result.history, KVSpec) == :ok
  end

  test "concurrent client history is linearizable under a partially dropped (no partition) network" do
    result = Engine.run(n: 4, mempool: chunked_mempool(), router: healed_router(), max_rounds: 12)
    assert Linearizability.check(result.history, KVSpec) == :ok
  end

  test "the checker detects a non-linearizable (stale-read) history" do
    # o1 writes x=1 and returns, then o2 reads x and observes 2 although nothing
    # has written 2 yet (the write of 2 happens after o2 returns). Realtime forces
    # order o1 -> o2 -> o3, where o2's observed result is impossible.
    stale_history = [
      %{client: :a, op: :write, args: {"x", 1}, res: :ok, start: 1, end: 2},
      %{client: :b, op: :read, args: {"x"}, res: {:ok, 2}, start: 3, end: 4},
      %{client: :c, op: :write, args: {"x", 2}, res: :ok, start: 5, end: 6}
    ]

    assert Linearizability.check(stale_history, KVSpec) == {:error, :no_linearizable_order}
    refute Linearizability.linearizable?(stale_history, KVSpec)
  end

  test "the checker accepts a valid concurrent history given as raw invoke/return events" do
    events = [
      {:invoke, :client_a, :write, {"x", 1}, 1},
      {:invoke, :client_b, :read, {"x"}, 2},
      {:ok, :client_a, :ok, 3},
      {:invoke, :client_a, :write, {"x", 2}, 4},
      {:ok, :client_b, {:ok, 1}, 5},
      {:ok, :client_a, :ok, 6}
    ]

    assert Linearizability.check_events(events, KVSpec) == :ok
  end

  # A demo sanity check that the public entry point runs end to end.
  test "public demo runs and returns a linearizability :ok" do
    assert BeamBft.demo() == :ok
  end
end
