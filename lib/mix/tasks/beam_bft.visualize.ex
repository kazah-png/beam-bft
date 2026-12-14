defmodule Mix.Tasks.BeamBft.Visualize do
  @shortdoc "Regenerates the BEAM-BFT SVG diagrams from live data"
  @moduledoc """
  Regenerates the README diagrams (`assets/*.svg`) from **live** data:

    * `diagram_consensus.svg` — from the real validator count / quorum math
    * `diagram_quorum.svg`    — from the quorum-intersection formula
    * `chart_benchmark.svg`   — from the actual deterministic benchmark run

      mix beam_bft.visualize

  The assets are plain, well-formed SVG that GitHub renders natively, so this
  keeps the visual documentation always in sync with the code.
  """
  use Mix.Task

  @impl true
  def run(_args) do
    Mix.Task.run("compile")
    written = BeamBft.Visualizer.write_all()
    Enum.each(written, fn {rel, path} -> IO.puts("#{rel}  ->  #{path}") end)
    :ok
  end
end
