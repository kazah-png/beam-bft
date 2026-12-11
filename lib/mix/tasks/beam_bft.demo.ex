defmodule Mix.Tasks.BeamBft.Demo do
  @shortdoc "Runs the BEAM-BFT consensus / chaos / linearizability demo"
  @moduledoc """
  Runs an end-to-end BEAM-BFT demo: a 4-validator cluster with a Byzantine
  equivocating proposer, three heights of concurrent client traffic under a
  chaotic router, printing the committed consensus rounds, the detected
  equivocation evidence and the linearizability verdict.

      mix beam_bft.demo
  """
  use Mix.Task

  @impl true
  def run(_args) do
    Mix.Task.run("compile")
    BeamBft.demo()
  end
end
