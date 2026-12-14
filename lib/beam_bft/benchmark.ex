defmodule BeamBft.Benchmark do
  @moduledoc """
  Deterministic convergence benchmark for the BFT consensus engine.

  Runs the pure `BeamBft.Consensus.Engine` under several fixed fault/chaos
  scenarios (validator count, Byzantine equivocators, drop probability) and
  reports deterministic metrics: heights committed, operations, latency in
  rounds-per-height, throughput in operations-per-round, and the number of
  detected equivocation evidence entries.

  Everything is seed-reproducible, so the benchmark is a stable artifact rather
  than a flaky integration test.
  """

  alias BeamBft.Consensus.{Block, Engine, TCPCluster, Validator}
  alias BeamBft.Network.ChaosRouter

  @doc """
  Runs a single benchmark scenario and returns its metrics map.

  Options: `:n`, `:heights`, `:per_height`, `:seed`, `:drop_prob`,
  `:byzantine`, `:max_rounds`.
  """
  @spec benchmark(keyword()) :: map()
  def benchmark(opts) do
    n = Keyword.get(opts, :n, 4)
    heights = Keyword.get(opts, :heights, 20)
    per_height = Keyword.get(opts, :per_height, 6)
    seed = Keyword.get(opts, :seed, 1)
    drop_prob = Keyword.get(opts, :drop_prob, 0.0)
    byzantine = Keyword.get(opts, :byzantine, [])

    result =
      Engine.run(
        n: n,
        mempool: mempool(heights, per_height),
        router: ChaosRouter.new(%{seed: seed, drop_prob: drop_prob}),
        byzantine: byzantine,
        max_rounds: Keyword.get(opts, :max_rounds, n + 8)
      )

    rounds_per_height = Enum.map(result.log, &(&1.round + 1))
    ops = length(result.history)
    committed = length(result.log)
    total_rounds = Enum.sum(rounds_per_height)

    %{
      n: n,
      f: div(n - 1, 3),
      heights: heights,
      heights_committed: committed,
      ops: ops,
      byzantine: byzantine,
      drop_prob: drop_prob,
      total_rounds: total_rounds,
      avg_rounds_per_height: safe_div(total_rounds, committed),
      ops_per_round: safe_div(ops, total_rounds),
      evidence: result.evidence |> Enum.uniq() |> length(),
      seed: seed
    }
  end

  @doc "The default deterministic benchmark scenario set."
  @spec scenarios() :: [keyword()]
  def scenarios do
    [
      [
        label: "n=4 f=1 honest",
        n: 4,
        heights: 20,
        per_height: 6,
        seed: 1,
        drop_prob: 0.0,
        byzantine: [],
        max_rounds: 16
      ],
      [
        label: "n=4 f=1 equivocating proposer",
        n: 4,
        heights: 20,
        per_height: 6,
        seed: 2,
        drop_prob: 0.05,
        byzantine: [1],
        max_rounds: 20
      ],
      [
        label: "n=7 f=2 two equivocators",
        n: 7,
        heights: 30,
        per_height: 6,
        seed: 3,
        drop_prob: 0.05,
        byzantine: [0, 1],
        max_rounds: 20
      ]
    ]
  end

  @doc "Runs every scenario and prints a summary table; returns the metrics rows."
  @spec summary() :: [map()]
  def summary do
    rows = Enum.map(scenarios(), fn s -> benchmark(s) |> Map.put(:label, s[:label]) end)
    print_table(rows)
    rows
  end

  @doc """
  Cross-checks that the pure deterministic `Engine` and the real-TCP `TCPCluster`
  converge to the **identical** committed log for the same honest workload.
  """
  @spec compare_engine_tcp(pos_integer(), pos_integer(), pos_integer()) :: map()
  def compare_engine_tcp(n \\ 4, heights \\ 3, per_height \\ 2) do
    workload = mempool(heights, per_height)

    engine = Engine.run(n: n, mempool: workload, router: ChaosRouter.new(%{seed: 0}))
    engine_log = Validator.committed_log(engine.validators[0])

    tcp = TCPCluster.run(n, workload)

    # Both paths must converge to the same committed *payload*: an identical
    # ordered transaction stream and final state roots. (The exact round/proposer
    # of a real-TCP block can vary with delivery timing, so we do not require
    # bit-for-bit block equality — that would be flaky and is not the safety
    # property we guarantee.)
    %{
      n: n,
      heights: heights,
      engine_heights: length(engine_log),
      tcp_heights: length(tcp.log),
      identical_streams:
        Enum.map(engine_log, &Enum.map(&1.transactions, fn tx -> tx.id end)) ==
          Enum.map(tcp.log, &Enum.map(&1.transactions, fn tx -> tx.id end)),
      identical_roots:
        Enum.map(engine_log, & &1.state_root) == Enum.map(tcp.log, & &1.state_root),
      identical_logs: identical_logs(engine_log, tcp.log)
    }
  end

  # Payload convergence helper: same height sequence, transaction ids and roots.
  defp identical_logs(a, b) when is_list(a) and is_list(b) do
    length(a) == length(b) and
      Enum.map(a, fn blk -> {blk.height, blk.state_root} end) ==
        Enum.map(b, fn blk -> {blk.height, blk.state_root} end) and
      Enum.map(a, &Enum.map(&1.transactions, fn tx -> tx.id end)) ==
        Enum.map(b, &Enum.map(&1.transactions, fn tx -> tx.id end))
  end

  # -- Internals -------------------------------------------------------------

  defp mempool(heights, per_height) do
    Map.new(1..heights, fn h ->
      txs =
        for j <- 1..per_height do
          %Block.Transaction{
            id: "#{h}-#{j}",
            client: :"c#{rem(j - 1, 20)}",
            op: :write,
            args: {"k#{rem(h + j, 10)}", h * 100 + j},
            nonce: j,
            timestamp: h * per_height + j
          }
        end

      {h, txs}
    end)
  end

  defp safe_div(_a, 0), do: 0
  defp safe_div(a, b), do: Float.round(a / b, 2)

  defp print_table(rows) do
    headers = [
      "scenario",
      "n",
      "f",
      "heights",
      "committed",
      "ops",
      "rounds",
      "avg_r/h",
      "ops/r",
      "evidence"
    ]

    widths =
      Map.new(headers, fn h ->
        lens = [to_string(h)] ++ Enum.map(rows, fn r -> to_string(Map.get(r, column_key(h))) end)
        {h, lens |> Enum.map(&String.length/1) |> Enum.max()}
      end)

    IO.puts(Enum.map_join(headers, "  ", fn h -> String.pad_trailing(h, widths[h]) end))
    IO.puts(String.duplicate("-", Enum.sum(Map.values(widths)) + (length(headers) - 1) * 2))

    Enum.each(rows, fn row ->
      IO.puts(
        Enum.map_join(headers, "  ", fn h ->
          String.pad_trailing(to_string(Map.get(row, column_key(h))), widths[h])
        end)
      )
    end)
  end

  defp column_key("scenario"), do: :label
  defp column_key("n"), do: :n
  defp column_key("f"), do: :f
  defp column_key("heights"), do: :heights
  defp column_key("committed"), do: :heights_committed
  defp column_key("ops"), do: :ops
  defp column_key("rounds"), do: :total_rounds
  defp column_key("avg_r/h"), do: :avg_rounds_per_height
  defp column_key("ops/r"), do: :ops_per_round
  defp column_key("evidence"), do: :evidence
end
