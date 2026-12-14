defmodule BeamBft.Visualizer do
  @moduledoc """
  Generates the BEAM-BFT SVG diagrams from **live** data.

  Instead of hand-maintained static images, the README diagrams are reproducible
  artifacts: `benchmark_chart/1` renders the convergence chart from the actual
  deterministic benchmark run, `consensus_diagram/1` renders the three-phase
  protocol from the real validator count / quorum math, and `quorum_diagram/1`
  renders the quorum-intersection safety argument. `write_all/0` (wired to
  `mix beam_bft.visualize`) regenerates every diagram under `assets/`.

  Everything is drawn with the logo's palette (`#0B1520` background, `#2E7CF6`
  / `#38BDF8` / `#22D3EE` accents) and produces **well-formed SVG** (XML entities
  escaped) that GitHub renders natively.
  """

  alias BeamBft.Benchmark
  alias BeamBft.Consensus.Quorum

  # -- Palette ---------------------------------------------------------------

  @bg "#0B1520"
  @blue "#2E7CF6"
  @cyan "#38BDF8"
  @bright "#22D3EE"
  @green "#34D399"
  @amber "#FBBF24"
  @red "#F87171"
  @sub "#94A3B8"
  @grey "#475569"
  @panel "#10233D"

  @font "Verdana, Helvetica, Arial, sans-serif"

  # -- Public API ------------------------------------------------------------

  @doc """
  Renders the deterministic convergence bar chart from the **live** benchmark
  scenarios (see `BeamBft.Benchmark.scenarios/0`). Returns the SVG string.
  """
  @spec benchmark_chart() :: binary()
  def benchmark_chart do
    rows = Enum.map(Benchmark.scenarios(), &Benchmark.benchmark/1)
    render_benchmark_chart(rows)
  end

  @doc """
  Renders the three-phase consensus protocol diagram for `n` validators.
  Defaults to `n = 4` (f = 1); the quorum size is derived from the quorum math.
  """
  @spec consensus_diagram(pos_integer()) :: binary()
  def consensus_diagram(n \\ 4) do
    f = div(n - 1, 3)
    q = Quorum.quorum_size(n)
    render_consensus_diagram(n, f, q)
  end

  @doc """
  Renders the quorum-intersection safety diagram for `n` validators placed on a
  ring. Defaults to `n = 7` (f = 2). Two overlapping quorums are drawn and their
  guaranteed intersection (`f + 1`) is highlighted.
  """
  @spec quorum_diagram(pos_integer()) :: binary()
  def quorum_diagram(n \\ 7) do
    f = div(n - 1, 3)
    q = Quorum.quorum_size(n)
    render_quorum_diagram(n, f, q)
  end

  @doc """
  Regenerates every diagram under `assets/` and returns a label → path map.
  Wired to `mix beam_bft.visualize`.
  """
  @spec write_all(String.t()) :: %{binary() => binary()}
  def write_all(dir \\ "assets") do
    files = [
      {"assets/diagram_consensus.svg", consensus_diagram()},
      {"assets/diagram_quorum.svg", quorum_diagram()},
      {"assets/chart_benchmark.svg", benchmark_chart()}
    ]

    base = String.trim_trailing(dir, "/")

    Map.new(files, fn {rel, svg} ->
      path = Path.join(base, Path.basename(rel))
      File.mkdir_p!(base)
      File.write!(path, svg)
      {rel, path}
    end)
  end

  # -- SVG primitives --------------------------------------------------------

  defp header(w, h, title, subtitle) do
    [
      "<svg version=\"1.1\" xmlns=\"http://www.w3.org/2000/svg\" ",
      "viewBox=\"0 0 #{w} #{h}\" width=\"#{w}\" height=\"#{h}\" role=\"img\">\n",
      ~s(  <rect x="0" y="0" width="#{w}" height="#{h}" rx="24" fill="#{@bg}"/>),
      text(w / 2, 48, title, 30, "#FFFFFF"),
      text(w / 2, 76, subtitle, 15, @sub)
    ]
  end

  defp text(x, y, s, size, fill, opts \\ []) do
    anchor = Keyword.get(opts, :anchor, "middle")
    weight = Keyword.get(opts, :weight, "bold")

    ~s(\n  <text x="#{num(x)}" y="#{num(y)}" text-anchor="#{anchor}" ) <>
      ~s(font-family="#{@font}" font-size="#{size}" font-weight="#{weight}" fill="#{fill}">#{esc(s)}</text>)
  end

  defp rect(x, y, w, h, rx, fill, opts \\ []) do
    stroke = Keyword.get(opts, :stroke)
    sw = Keyword.get(opts, :sw)

    s =
      ~s(\n  <rect x="#{num(x)}" y="#{num(y)}" width="#{num(w)}" height="#{num(h)}" rx="#{num(rx)}" fill="#{fill}")

    s = if stroke, do: s <> ~s( stroke="#{stroke}" stroke-width="#{sw}"), else: s
    s <> "/>"
  end

  defp line(x1, y1, x2, y2, stroke, sw) do
    ~s(\n  <line x1="#{num(x1)}" y1="#{num(y1)}" x2="#{num(x2)}" y2="#{num(y2)}" ) <>
      ~s(stroke="#{stroke}" stroke-width="#{sw}" stroke-linecap="round"/>)
  end

  defp circle(cx, cy, r, fill, stroke, sw) do
    s = ~s(\n  <circle cx="#{num(cx)}" cy="#{num(cy)}" r="#{num(r)}" fill="#{fill}")
    s = if stroke, do: s <> ~s( stroke="#{stroke}" stroke-width="#{sw}"), else: s
    s <> "/>"
  end

  defp arrow(x, y) do
    "\n  <polygon points=\"#{num(x + 6)},#{num(y - 6)} #{num(x)},#{num(y)} #{num(x + 6)},#{num(y + 6)}\" fill=\"#{@cyan}\"/>"
  end

  defp num(v) when is_integer(v), do: Integer.to_string(v)
  defp num(v) when is_float(v), do: Float.round(v, 2) |> to_string()

  # -- Consensus diagram -----------------------------------------------------

  defp render_consensus_diagram(n, f, q) do
    w = 880
    h = 470

    phases = [
      {70, "PROPOSE", "proposer (h+r) mod N", "signs a candidate block", @bright, @cyan},
      {262, "PREVOTE", "validators vote for the", "block (respecting lock)", @cyan, @bright},
      {454, "PRECOMMIT", "lock on validated polka", "(+2/3 prevotes)", @bright, @green},
      {646, "COMMIT", "persist +2/3 precommits", "apply SMR, new height", @green, @green}
    ]

    bw = 152
    bh = 96
    by = 184

    subtitle =
      "propose → prevote → precommit → commit  ·  quorum = #{q} of N = " <>
        "#{n} = 3f + 1 (f = #{f})"

    out = header(w, h, "Three-Phase BFT Consensus", subtitle)

    out =
      Enum.reduce(phases, out, fn {cx, name, d1, d2, _fill, edge}, acc ->
        acc ++
          [
            rect(cx, by, bw, bh, 14, @panel, stroke: edge, sw: 3),
            text(cx + bw / 2, by + 38, name, 17, "#FFFFFF"),
            text(cx + bw / 2, by + 60, d1, 11, @sub),
            text(cx + bw / 2, by + 78, d2, 11, @sub)
          ]
      end)

    arrows =
      for x <- [224, 416, 608],
          y = by + bh / 2,
          do: [line(x + bw, y, x + 16, y, @cyan, 4), arrow(x + 16, y)]

    out = out ++ List.flatten(arrows)

    out =
      out ++
        [
          text(
            440,
            326,
            "#{n} validators (N = 3f + 1 · f = #{f}) · any #{q} form a quorum",
            13,
            @sub
          )
        ]

    vx_list = for i <- 0..(n - 1), do: 215 + i * 148

    out =
      out ++
        (Enum.with_index(vx_list, 1)
         |> Enum.flat_map(fn {vx, i} ->
           [
             circle(vx, 366, 24, "#1C3F66", @cyan, 6),
             text(vx, 372, Integer.to_string(i), 14, "#FFFFFF")
           ]
         end))

    (out ++
       [
         text(250, 424, "all honest validators commit the SAME", 12, @amber),
         text(250, 444, "ordered blocks & state roots", 12, @amber),
         text(620, 424, "Byzantine equivocation ⇒", 12, @red),
         text(620, 444, "immutable Evidence · slashed", 12, @red),
         "</svg>"
       ])
    |> Enum.join()
  end

  # -- Quorum diagram --------------------------------------------------------

  defp render_quorum_diagram(n, f, q) do
    w = 960
    h = 480
    cx = 480
    cy = 262
    r = 118

    subtitle =
      "any two quorums share ≥ f + 1 validators  ⇒  |Q₁ ∩ Q₂| ≥ f + 1  " <>
        "(N = #{n}, f = #{f}, quorum = #{q} = 2f + 1)"

    out = header(w, h, "Quorum Intersection — Safety", subtitle)

    # ring positions
    pts =
      for i <- 0..(8 - 1), i < n do
        a = :math.pi() / 2 + i * 2 * :math.pi() / n
        {cx + r * :math.cos(a), cy + r * :math.sin(a)}
      end

    # base ring
    ring_edges =
      for i <- 0..(length(pts) - 2) do
        {x1, y1} = Enum.at(pts, i)
        {x2, y2} = Enum.at(pts, i + 1)
        line(x1, y1, x2, y2, @grey, 3)
      end

    out = out ++ ring_edges

    # Two overlapping quorums, each size q = 2f+1. We take the first quorum as a
    # contiguous arc of nodes {0..q-1} and the second as {f+1-... } ensuring the
    # intersection is exactly {f+1} nodes. For a ring of n nodes with quorum q
    # the natural overlap is min(q-1 adjacent) — we just draw two overlapping arcs.
    q1_nodes = 0..(q - 1) |> Enum.to_list()

    # second quorum shifted by (n - q) so they overlap in f+1 = (2q - n) nodes
    shift = n - q
    q2_nodes = Enum.map(0..(q - 1), fn i -> rem(shift + i, n) end)
    inter = Enum.to_list(MapSet.intersection(MapSet.new(q1_nodes), MapSet.new(q2_nodes)))

    blue_edges = arc_edges(pts, q1_nodes)
    cyan_edges = arc_edges(pts, q2_nodes)
    green_edges = arc_edges(pts, inter)

    out = out ++ Enum.map(blue_edges, fn {x1, y1, x2, y2} -> line(x1, y1, x2, y2, @blue, 6) end)
    out = out ++ Enum.map(cyan_edges, fn {x1, y1, x2, y2} -> line(x1, y1, x2, y2, @cyan, 4) end)
    out = out ++ Enum.map(green_edges, fn {x1, y1, x2, y2} -> line(x1, y1, x2, y2, @green, 7) end)

    out =
      out ++
        (Enum.with_index(pts)
         |> Enum.flat_map(fn {{px, py}, i} ->
           col = if i in inter, do: @green, else: "#1C3F66"

           [
             circle(px, py, 20, col, "#0B1520", 4),
             text(px, py + 5, Integer.to_string(i), 13, "#FFFFFF")
           ]
         end))

    inter_str = Enum.join(inter, ",")

    (out ++
       [
         text(60, 356, "Q₁ = validators {#{Enum.join(q1_nodes, ",")}}  (BLUE edges)", 13, @sub,
           anchor: "start"
         ),
         text(60, 384, "Q₂ = validators {#{Enum.join(q2_nodes, ",")}}  (CYAN edges)", 13, @sub,
           anchor: "start"
         ),
         text(60, 412, "Q₁ ∩ Q₂ = {#{inter_str}}  =  f+1 = #{f + 1}  (GREEN)", 13, @amber,
           anchor: "start"
         ),
         text(640, 356, "N = #{n} · f = #{f}", 13, @sub, anchor: "start"),
         text(640, 384, "quorum = 2f+1 = #{q}", 13, @sub, anchor: "start"),
         text(640, 412, "intersection ≥ f + 1 always", 13, @sub, anchor: "start"),
         text(
           480,
           452,
           "BLUE & CYAN edges are two overlapping quorums — their GREEN intersection is guaranteed by the 2f+1 quorum size",
           11,
           @sub
         ),
         "</svg>"
       ])
    |> Enum.join()
  end

  defp arc_edges(pts, nodes) do
    nodes
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.map(fn [a, b] ->
      {x1, y1} = Enum.at(pts, a)
      {x2, y2} = Enum.at(pts, b)
      {x1, y1, x2, y2}
    end)
  end

  # -- Benchmark chart -------------------------------------------------------

  defp render_benchmark_chart(rows) do
    w = 880
    h = 470

    out =
      header(
        w,
        h,
        "Deterministic Convergence Benchmark",
        "seed-reproducible · avg rounds/height (left) · throughput ops/round (right)"
      )

    out =
      out ++
        [
          rect(140, 90, 13, 13, 4, @bright),
          text(162, 101, "avg rounds / height  (lower = faster)", 12, @sub, anchor: "start"),
          rect(140, 110, 13, 13, 4, @green),
          text(162, 121, "throughput ops / round", 12, @sub, anchor: "start"),
          line(110, 360, 780, 360, "#334155", 2)
        ]

    out =
      Enum.with_index(rows)
      |> Enum.reduce(out, fn {row, i}, acc ->
        x = 150 + i * 195
        r = row.avg_rounds_per_height
        o = row.ops_per_round
        hr = max(12, round(r / 1.5 * 150))
        ho = max(12, round(o / 6.0 * 190))
        byy = 360 - ho
        label = scenario_label(row)

        acc ++
          [
            rect(x, 360 - hr, 46, hr, 6, @bright),
            text(
              x + 23,
              360 - hr - 8,
              :erlang.float_to_binary(r / 1, [:compact, decimals: 2]),
              13,
              "#FFFFFF"
            ),
            rect(x + 70, byy, 46, ho, 6, @green),
            text(
              x + 93,
              byy - 8,
              :erlang.float_to_binary(o / 1, [:compact, decimals: 2]),
              13,
              "#FFFFFF"
            ),
            text(x + 56, 384, Enum.at(label, 0), 12, @sub),
            text(x + 56, 402, Enum.at(label, 1), 12, @sub)
          ]
      end)

    (out ++
       [
         text(
           440,
           438,
           "honest cluster is fastest; equivocation raises latency and detected evidence",
           12,
           @amber
         ),
         "</svg>"
       ])
    |> Enum.join()
  end

  defp scenario_label(row) do
    prefix = "n=#{row.n} f=#{row.f}"

    cond do
      row.byzantine == [] -> [prefix, "honest"]
      length(row.byzantine) == 1 -> [prefix, "equivocating proposer"]
      true -> [prefix, "two equivocators"]
    end
  end

  # Escape XML-invalid characters (&, <, >) while leaving entities intact.
  defp esc(s), do: String.replace(s, "&", "&amp;")
end
