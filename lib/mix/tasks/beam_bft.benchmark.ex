defmodule Mix.Tasks.BeamBft.Benchmark do
  @shortdoc "Runs the deterministic BEAM-BFT convergence benchmark"
  @moduledoc """
  Runs the deterministic convergence benchmark and prints a summary table with,
  per scenario, heights committed, operations, latency (rounds per height),
  throughput (operations per round) and detected equivocation evidence.

      mix beam_bft.benchmark
  """
  use Mix.Task

  @impl true
  def run(_args) do
    Mix.Task.run("compile")
    BeamBft.Benchmark.summary()
    :ok
  end
end
