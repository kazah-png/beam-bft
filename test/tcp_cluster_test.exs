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

  test "TCP consensus is deterministic for a fixed setup" do
    a = TCPCluster.run(4, TestSupport.mempool(2))
    b = TCPCluster.run(4, TestSupport.mempool(2))
    assert a.log == b.log
  end
end
