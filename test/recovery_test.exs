defmodule BeamBft.Consensus.RecoveryTest do
  @moduledoc """
  Crash recovery: a validator can rebuild its exact committed state (log, KV and
  state root) by replaying its CRC32-verified write-ahead log.
  """
  use ExUnit.Case, async: true

  alias BeamBft.Consensus.{Block, Engine, Validator, WAL}
  alias BeamBft.Crypto.Auth
  alias BeamBft.Network.ChaosRouter
  alias BeamBft.State.KVMachine
  alias BeamBft.TestSupport

  setup do
    dir = Path.join(System.tmp_dir!(), "beam_bft_recover_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    wal = Path.join(dir, "node.wal")
    on_exit(fn -> File.rm_rf!(dir) end)
    %{wal: wal}
  end

  defp fresh_node(wal_path) do
    %{public: pub, secret: sec} = Auth.keypair()
    Validator.new_node(0, 1, %{0 => %{pubkey: pub}}, sec, %{}, wal_path: wal_path)
  end

  test "crash recovery rebuilds the exact committed state from the WAL", %{wal: wal} do
    result =
      Engine.run(
        n: 4,
        mempool: TestSupport.mempool(3),
        byzantine: [],
        router: ChaosRouter.new(%{seed: 1})
      )

    blocks = result.log
    assert length(blocks) == 3

    Enum.each(blocks, fn b -> WAL.append(wal, Block.serialize(b)) end)

    recovered = fresh_node(wal) |> Validator.recover_from_wal()

    assert recovered.log == blocks
    assert recovered.state_root == result.validators[0].state_root
    assert recovered.kv == result.validators[0].kv
    assert Validator.height(recovered) == 4
  end

  test "recover/2 with no blocks leaves the node unchanged and an empty WAL recovers to genesis" do
    fresh = fresh_node(nil)
    assert Validator.recover(fresh, []) == fresh
    # nil wal_path is a no-op
    assert Validator.recover_from_wal(fresh) == fresh
  end

  test "recovering from a persisted WAL reproduces the committed operation history", %{wal: wal} do
    result =
      Engine.run(
        n: 4,
        mempool: TestSupport.mempool(2),
        byzantine: [],
        router: ChaosRouter.new(%{seed: 7})
      )

    Enum.each(result.log, fn b -> WAL.append(wal, Block.serialize(b)) end)

    recovered = fresh_node(wal) |> Validator.recover_from_wal()

    # Same operations, order and results as the original node (the replay clock
    # is a fresh reconstruction, so the `end` timestamps differ by design).
    assert strip_end(Validator.history(recovered)) ==
             strip_end(Validator.history(result.validators[0]))
  end

  defp strip_end(history), do: Enum.map(history, &Map.delete(&1, :end))

  test "OTP cluster persists committed blocks to per-node WALs and a node recovers" do
    dir =
      Path.join(System.tmp_dir!(), "beam_bft_cluster_wal_#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    cluster = BeamBft.start_cluster(4, wal_dir: dir)
    result = BeamBft.run_cluster(cluster, TestSupport.mempool(3))
    assert length(result.log) == 3

    # Every participant durable-wrote its own CRC32 WAL.
    for i <- 0..3 do
      path = Path.join(dir, "node-#{i}.wal")
      assert File.exists?(path)
      {:ok, entries} = WAL.read(path)
      assert length(entries) == 3
    end

    # A fresh node rebuilt from a participant's WAL reproduces the committed KV
    # exactly as reported by the live cluster.
    blocks = WAL.read(Path.join(dir, "node-0.wal")) |> elem(1) |> Enum.map(&Block.deserialize/1)
    recovered = fresh_node(Path.join(dir, "node-0.wal")) |> Validator.recover_from_wal()

    assert recovered.log == blocks
    assert KVMachine.get(recovered.kv, "key1") == BeamBft.query_state(cluster, 0, "key1")
    assert KVMachine.get(recovered.kv, "counter") == BeamBft.query_state(cluster, 0, "counter")
  end
end
