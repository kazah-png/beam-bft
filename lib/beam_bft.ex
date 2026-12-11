defmodule BeamBft do
  @moduledoc """
  BEAM-BFT public API.

  A self-contained Byzantine Fault-Tolerant state-machine-replication engine and
  delta-state CRDT store written on the Erlang/OTP built-ins (`:crypto`, `:rand`,
  OTP `GenServer` / `DynamicSupervisor` / `Registry`) with **zero external
  consensus or database libraries**.

  Two execution modes are offered:

    * `simulate/1` — the fully **deterministic** driver over the pure validator
      state machine and seedable `ChaosRouter`. It is what the verification
      suite uses, because it is reproducible bit-for-bit under arbitrary chaos.
    * OTP cluster — `start_cluster/2` + `run_cluster/2` run consensus through a
      set of supervised `ValidatorServer` GenServer processes (the deployment
      path), still synchronous and deterministic for testing.
  """

  alias BeamBft.Consensus.{Cluster, Engine}
  alias BeamBft.State.DeltaCRDT
  alias BeamBft.Verifier.{KVSpec, Linearizability}

  # ---------------------------------------------------------------------------
  # Deterministic simulation
  # ---------------------------------------------------------------------------

  @doc """
  Runs the deterministic consensus over all heights in `mempool` (options are
  forwarded to `BeamBft.Consensus.Engine.run/1`).
  """
  @spec simulate(keyword()) :: map()
  def simulate(opts \\ []) when is_list(opts), do: Engine.run(opts)

  # ---------------------------------------------------------------------------
  # Live OTP cluster
  # ---------------------------------------------------------------------------

  @doc "Starts an N-validator OTP cluster coordinator."
  @spec start_cluster(pos_integer(), keyword()) :: pid()
  def start_cluster(n, opts \\ []) do
    ensure_started()
    {:ok, pid} = Cluster.start_link([n: n] ++ opts)
    pid
  end

  @doc "Runs consensus over `mempool` through the OTP validator processes."
  @spec run_cluster(pid(), map()) :: %{log: list(), history: list(), nodes: map()}
  def run_cluster(cluster, mempool), do: Cluster.run(cluster, mempool)

  @doc "Reads a key from the replicated KV state of validator `id` in a live cluster."
  @spec query_state(pid(), term(), term()) :: term()
  def query_state(cluster, validator, key), do: Cluster.query_state(cluster, validator, key)

  @doc "Verifies that the history committed by a run is linearizable."
  @spec linearizable?(list(), module()) :: boolean()
  def linearizable?(history, spec \\ KVSpec), do: Linearizability.linearizable?(history, spec)

  # ---------------------------------------------------------------------------
  # Delta-state CRDTs (edge reads)
  # ---------------------------------------------------------------------------

  @doc "A fresh Add-Wins Observed-Remove Set."
  @spec crdt_set() :: DeltaCRDT.AWORSet.t()
  def crdt_set, do: DeltaCRDT.AWORSet.new()

  @doc "A fresh Positive-Negative Counter."
  @spec crdt_counter() :: DeltaCRDT.PNCounter.t()
  def crdt_counter, do: DeltaCRDT.PNCounter.new()

  @spec crdt_join(term(), term()) :: term()
  def crdt_join(a, b), do: DeltaCRDT.join(a, b)

  # ---------------------------------------------------------------------------
  # Demo
  # ---------------------------------------------------------------------------

  @doc """
  Runs a complete demo: a 4-validator cluster (`N = 4, f = 1`) with one Byzantine
  equivocating proposer, three heights of concurrent client traffic under a
  chaotic router, printing the committed consensus rounds, the detected
  equivocation evidence, and the linearizability verdict.
  """
  @spec demo() :: :ok
  def demo do
    IO.puts("BEAM-BFT — Byzantine Fault-Tolerant Consensus & Deterministic Chaos Verifier")
    IO.puts("")

    n = 4
    f = div(n - 1, 3)
    byzantine = [1]

    mempool = demo_workload()

    router =
      BeamBft.Network.ChaosRouter.new(%{
        seed: 7,
        drop_prob: 0.05,
        equivocators: byzantine
      })

    IO.puts(
      "Topology   : N=#{n} validators, f=#{f}, quorum=#{BeamBft.Consensus.Quorum.quorum_size(n)} (2f+1)"
    )

    IO.puts("Byzantine  : #{inspect(byzantine)} (equivocating proposer)")
    IO.puts("Chaos      : seed=7, drop_prob=0.05")
    IO.puts("")

    result =
      Engine.run(n: n, mempool: mempool, router: router, byzantine: byzantine, max_rounds: 24)

    IO.puts("── Committed consensus rounds ──────────────────────────────")

    Enum.each(result.log, fn block ->
      IO.puts(
        "  height=#{block.height} proposer=#{block.proposer} txs=#{length(block.transactions)} " <>
          "state_root=0x#{Base.encode16(block.state_root, case: :lower) |> binary_part(0, 16)}..."
      )
    end)

    IO.puts("")
    IO.puts("── Byzantine equivocation evidence ─────────────────────────")
    evidence = result.evidence |> Enum.uniq()

    if evidence == [] do
      IO.puts("  (none observed on this seed)")
    else
      Enum.each(evidence, fn %{validator_pubkey: pk, height: h, round: r, kind: k} ->
        IO.puts(
          "  equivoca=0x#{Base.encode16(pk, case: :lower) |> binary_part(0, 8)}... height=#{h} round=#{r} kind=#{k}"
        )
      end)
    end

    IO.puts("")
    IO.puts("── Linearizability verification ────────────────────────────")
    IO.puts("  operations committed: #{length(result.history)}")

    case Linearizability.check(result.history, KVSpec) do
      :ok ->
        IO.puts("  verdict: :ok  (history is LINEARIZABLE — no split brain)")

      {:error, :no_linearizable_order} ->
        IO.puts("  verdict: {:error, :no_linearizable_order} (SPLIT BRAIN DETECTED)")
    end

    IO.puts("")
    :ok
  end

  defp demo_workload do
    ops = [
      {:write, {"k", 1}},
      {:write, {"k", 2}},
      {:read, {"k"}},
      {:cas, {"k", 2, 3}},
      {:increment, {"count"}},
      {:increment, {"count"}},
      {:read, {"count"}},
      {:write, {"balance", 100}},
      {:cas, {"balance", 100, 90}},
      {:read, {"balance"}},
      {:write, {"k", 4}},
      {:cas, {"k", 4, 5}},
      {:read, {"k"}},
      {:increment, {"count"}},
      {:write, {"log", :a}},
      {:cas, {"k", 5, 6}},
      {:increment, {"count"}},
      {:read, {"count"}}
    ]

    txs =
      ops
      |> Enum.with_index()
      |> Enum.map(fn {{op, args}, i} ->
        %BeamBft.Consensus.Block.Transaction{
          id: "t#{i}",
          client: :"client_#{rem(i, 20)}",
          op: op,
          args: args,
          nonce: i,
          timestamp: i
        }
      end)

    txs
    |> Enum.chunk_every(6)
    |> Enum.with_index(1)
    |> Map.new(fn {chunk, height} -> {height, chunk} end)
  end

  defp ensure_started do
    case Application.ensure_all_started(:beam_bft) do
      {:ok, _} -> :ok
      {:error, reason} -> raise "could not start :beam_bft: #{inspect(reason)}"
    end
  end
end
