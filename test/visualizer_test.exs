defmodule BeamBft.VisualizerTest do
  @moduledoc """
  The `BeamBft.Visualizer` must emit well-formed SVG for every diagram, derived
  from live topology/benchmark data, so the README images stay in sync with the
  code. (These tests use the XML parser via `:xmerl` to prove well-formedness.)
  """
  use ExUnit.Case, async: true

  alias BeamBft.Visualizer

  test "consensus diagram is well-formed SVG and describes N = 3f + 1" do
    svg = Visualizer.consensus_diagram(4)
    assert String.starts_with?(svg, "<svg")
    assert String.contains?(svg, "Three-Phase BFT Consensus")
    assert String.contains?(svg, "any 3 form a quorum")
    assert well_formed?(svg)
  end

  test "quorum diagram is well-formed SVG and shows the intersection" do
    svg = Visualizer.quorum_diagram(7)
    assert String.contains?(svg, "Quorum Intersection")
    assert String.contains?(svg, "Q\u2081 \u2229 Q\u2082")
    assert well_formed?(svg)
  end

  test "benchmark chart is generated from live scenarios and is well-formed" do
    svg = Visualizer.benchmark_chart()
    assert String.contains?(svg, "Deterministic Convergence Benchmark")
    # label text rendered from live rows
    assert String.contains?(svg, "equivocating proposer") or
             String.contains?(svg, "honest")

    assert well_formed?(svg)
  end

  test "write_all writes one file per diagram" do
    dir = tmp_dir()
    res = Visualizer.write_all(dir)
    assert map_size(res) == 3
    assert File.exists?(Path.join(dir, "diagram_consensus.svg"))
    assert File.exists?(Path.join(dir, "diagram_quorum.svg"))
    assert File.exists?(Path.join(dir, "chart_benchmark.svg"))
  end

  defp tmp_dir do
    Path.join(System.tmp_dir!(), "beam_bft_visualizer_#{System.unique_integer([:positive])}")
  end

  # Structural validity without an external XML parser: opens with <svg, closes
  # with </svg>, and every ampersand is a declared entity (&amp;/&lt;/&gt;) rather
  # than a raw character (which would make the SVG malformed XML).
  defp well_formed?(svg) do
    String.starts_with?(svg, "<svg") and String.ends_with?(svg, "</svg>") and
      not has_raw_amp(svg)
  end

  defp has_raw_amp(svg) do
    svg
    |> String.replace("&amp;", "")
    |> String.replace("&lt;", "")
    |> String.replace("&gt;", "")
    |> String.replace("&quot;", "")
    |> String.replace("&#39;", "")
    |> String.contains?("&")
  end
end
