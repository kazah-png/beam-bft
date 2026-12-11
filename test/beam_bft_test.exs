defmodule BeamBftTest do
  use ExUnit.Case, async: true

  alias BeamBft.State.DeltaCRDT

  test "deterministic simulation is reproducible for a fixed seed" do
    opts = [
      n: 4,
      mempool: BeamBft.TestSupport.mempool(3),
      router: BeamBft.Network.ChaosRouter.new(%{seed: 5})
    ]

    a = BeamBft.simulate(opts)
    b = BeamBft.simulate(opts)

    assert BeamBft.Consensus.Validator.committed_log(a.validators[0]) ==
             BeamBft.Consensus.Validator.committed_log(b.validators[0])
  end

  test "delta-state CRDT helpers construct and join" do
    set = BeamBft.crdt_set()
    set = DeltaCRDT.AWORSet.add(set, :a, :key)
    copy = BeamBft.crdt_set() |> DeltaCRDT.AWORSet.add(:b, :key)
    joined = BeamBft.crdt_join(set, copy)
    assert DeltaCRDT.AWORSet.member?(joined, :key)
  end
end
