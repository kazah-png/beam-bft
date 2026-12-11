defmodule BeamBft.BenchmarkTest do
  @moduledoc """
  The deterministic benchmark must produce sane, reproducible metrics: full
  height commitment, operation counts, bounded latency and detectable
  equivocation evidence.
  """
  use ExUnit.Case, async: false

  alias BeamBft.Benchmark

  test "honest cluster commits every height with deterministic, reproducible metrics" do
    opts = [n: 4, heights: 10, per_height: 4, seed: 1, byzantine: []]
    a = Benchmark.benchmark(opts)
    b = Benchmark.benchmark(opts)

    assert a == b
    assert a.heights_committed == 10
    assert a.ops == 40
    assert a.total_rounds >= 10
    assert a.avg_rounds_per_height >= 1.0
    assert a.ops_per_round > 0
    assert a.evidence == 0
  end

  test "an equivocating proposer generates equivocation evidence and spends extra rounds" do
    honest = Benchmark.benchmark(n: 4, heights: 12, per_height: 4, seed: 1, byzantine: [])
    equiv = Benchmark.benchmark(n: 4, heights: 12, per_height: 4, seed: 1, byzantine: [1])

    assert equiv.heights_committed == 12
    assert equiv.evidence >= 1
    # equivocation costs at least one extra round on a height
    assert equiv.total_rounds > honest.total_rounds
  end

  test "a 7-node (f=2) cluster still commits every height under two equivocators" do
    m = Benchmark.benchmark(n: 7, heights: 12, per_height: 4, seed: 3, byzantine: [0, 1])

    assert m.heights_committed == 12
    assert m.evidence >= 1
    assert m.ops == 48
  end

  test "summary runs all default scenarios without error" do
    rows = BeamBft.Benchmark.summary()
    assert length(rows) == length(BeamBft.Benchmark.scenarios())
    assert Enum.all?(rows, &(&1.heights_committed == &1.heights))
  end

  test "pure Engine and real-TCP TCPCluster converge to identical committed state" do
    m = BeamBft.Benchmark.compare_engine_tcp(4, 3, 2)
    assert m.identical_logs
    assert m.engine_heights == 3
    assert m.tcp_heights == 3
  end
end
