defmodule BeamBft.Consensus.Cluster do
  @moduledoc """
  A live OTP cluster coordinator.

  On `build/1` it instantiates `n` supervised `ValidatorServer` processes (hosted
  by `BeamBft.ValidatorSupervisor`, registered in `BeamBft.Registry`), then on
  `run/2` it drives a full multi-height consensus *through those processes* using
  synchronous `GenServer.call` delivery — so a live run is still deterministic
  and reproducible. This is the deployment path that the pure `Engine` mirrors
  for reproducible chaos testing.
  """

  use GenServer

  alias BeamBft.Consensus.{Block, Validator, ValidatorServer}
  alias BeamBft.Crypto.Auth
  alias BeamBft.Network.ChaosRouter
  alias BeamBft.State.KVMachine

  @registry BeamBft.Registry
  @sup BeamBft.ValidatorSupervisor

  defstruct n: 4, nodes: %{}, router: nil, byzantine: [], max_rounds: 4, wal_dir: nil

  # -- Client API ------------------------------------------------------------

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "Instantiates the validator processes for the cluster."
  @spec build(pid(), map()) :: :ok
  def build(cluster, mempool), do: GenServer.call(cluster, {:build, mempool})

  @doc "Runs consensus over all heights in `mempool` via the GenServer validators."
  @spec run(pid(), map()) :: %{log: list(), history: list(), nodes: map()}
  def run(cluster, mempool), do: GenServer.call(cluster, {:run, mempool})

  @doc "Reads a key from the KV machine of validator `id`."
  @spec query_state(pid(), term(), term()) :: term()
  def query_state(cluster, id, key) do
    GenServer.call(cluster, {:query, id, key})
  end

  # -- Server ----------------------------------------------------------------

  @impl true
  def init(opts) do
    {:ok,
     %__MODULE__{
       n: Keyword.get(opts, :n, 4),
       router: Keyword.get(opts, :router, ChaosRouter.new(%{})),
       wal_dir: Keyword.get(opts, :wal_dir)
     }}
  end

  @impl true
  def handle_call({:build, mempool}, _from, state) do
    nodes = start_validators(state.n, mempool, state.wal_dir)
    {:reply, :ok, %{state | nodes: nodes}}
  end

  def handle_call({:run, mempool}, _from, state) do
    nodes = start_validators(state.n, mempool, state.wal_dir)
    state = %{state | nodes: nodes}

    seed_clock = total_txs(mempool)
    {state, _clock} = run_heights(state, nodes, Enum.sort(Map.keys(mempool)), seed_clock)

    v0 = nodes |> Map.values() |> hd() |> ValidatorServer.state()
    log = Validator.committed_log(v0)
    history = Validator.history(v0)

    {:reply, %{log: log, history: history, nodes: nodes}, state}
  end

  def handle_call({:query, id, key}, _from, state) do
    v = state.nodes[id] |> ValidatorServer.state()
    {:reply, KVMachine.get(v.kv, key), state}
  end

  # -- Bootstrapping ---------------------------------------------------------

  defp start_validators(n, mempool, wal_dir) do
    keys = for i <- 0..(n - 1), do: {i, Auth.keypair()}
    validators = Map.new(keys, fn {i, k} -> {i, %{pubkey: k.public, name: "validator-#{i}"}} end)

    Enum.reduce(keys, %{}, fn {i, k}, acc ->
      init_state =
        Validator.new_node(i, n, validators, k.secret, mempool,
          wal_path: wal_path_for(wal_dir, i)
        )
        |> Validator.recover_from_wal()

      {:ok, pid} = DynamicSupervisor.start_child(@sup, {ValidatorServer, {init_state}})
      Registry.register(@registry, validator_key(i), pid)
      Map.put(acc, i, pid)
    end)
  end

  defp wal_path_for(nil, _i), do: nil
  defp wal_path_for(dir, i), do: Path.join(dir, "node-#{i}.wal")

  defp validator_key(i), do: {:beam_bft, :validator, i}

  # -- Round driving ---------------------------------------------------------

  defp run_heights(state, _nodes, [], clock), do: {state, clock}

  defp run_heights(state, nodes, [height | rest], clock) do
    clock = run_rounds(state, nodes, height, 0, clock)
    run_heights(state, nodes, rest, clock)
  end

  defp run_rounds(_state, _nodes, _h, round, _clock) when round >= 16,
    do: raise("BEAM-BFT liveness violation in OTP cluster")

  defp run_rounds(state, nodes, height, round, clock) do
    # Propose
    propose_phase(state, nodes, height, round)

    # Prevote
    prevotes = Enum.map(nodes, fn {id, pid} -> {id, ValidatorServer.prevote(pid)} end)
    broadcast(state, nodes, prevotes, round)

    # Precommit
    precommits = Enum.map(nodes, fn {id, pid} -> {id, ValidatorServer.precommit(pid)} end)
    broadcast(state, nodes, precommits, round)

    case find_commit(nodes) do
      :error ->
        Enum.each(nodes, fn {_id, pid} -> ValidatorServer.advance(pid) end)
        run_rounds(state, nodes, height, round + 1, clock)

      block ->
        now = clock + 1
        Enum.each(nodes, fn {_id, pid} -> ValidatorServer.apply_commit(pid, block, now) end)
        now + length(block.transactions) + 1
    end
  end

  defp propose_phase(state, nodes, height, round) do
    proposer = Validator.proposer(height, round, map_size(nodes))

    if proposer in state.byzantine do
      pro = ValidatorServer.propose(nodes[proposer])

      if pro != nil do
        ev = craft_equivocation(pro, state, nodes)
        ids = Map.keys(nodes) |> Enum.sort()

        Enum.each(ids, fn id ->
          msg = if rem(id, 2) == 0, do: {:proposal, pro}, else: {:proposal, ev}
          if deliver?(state, proposer, id, round), do: ValidatorServer.deliver(nodes[id], msg)
        end)
      end
    else
      prop = ValidatorServer.propose(nodes[proposer])

      if prop != nil do
        Enum.each(nodes, fn {id, pid} ->
          if deliver?(state, proposer, id, round),
            do: ValidatorServer.deliver(pid, {:proposal, prop})
        end)
      end
    end
  end

  defp craft_equivocation(%Block.Proposal{} = prop, _state, nodes) do
    sentinel = %Block.Transaction{
      id: "equivocation-#{prop.height}-#{prop.round}",
      client: :byzantine,
      op: :write,
      args: {:equivocation, prop.height, prop.round},
      timestamp: nil
    }

    block = %{prop.block | transactions: prop.block.transactions ++ [sentinel]}
    block = %{block | hash: Block.hash(block)}

    proposal = %Block.Proposal{
      height: prop.height,
      round: prop.round,
      proposer: prop.proposer,
      block: block,
      signature: nil
    }

    secret = nodes[prop.proposer] |> ValidatorServer.state() |> Map.fetch!(:secret)
    %{proposal | signature: Auth.sign(Block.proposal_signed(proposal), secret)}
  end

  defp broadcast(state, nodes, messages, round) do
    Enum.each(nodes, fn {id, pid} ->
      Enum.each(messages, fn {from, {kind, msg}} ->
        if deliver?(state, from, id, round), do: ValidatorServer.deliver(pid, {kind, msg})
      end)
    end)
  end

  defp deliver?(%{router: router}, from, to, round) do
    not (ChaosRouter.isolated?(router, from, to) or
           ChaosRouter.drop?(router, from, to, {:round, round}))
  end

  defp find_commit(nodes) do
    Enum.find_value(nodes, :error, fn {_id, pid} ->
      s = ValidatorServer.state(pid)

      case Validator.committed?(s) do
        {:ok, hash} ->
          case find_block(nodes, hash) do
            nil -> nil
            block -> block
          end

        :error ->
          nil
      end
    end)
  end

  defp find_block(nodes, hash) do
    Enum.find_value(nodes, nil, fn {_id, pid} ->
      s = ValidatorServer.state(pid)

      if s.proposal_valid and s.proposal != nil and s.proposal.block.hash == hash do
        s.proposal.block
      end
    end)
  end

  defp total_txs(mempool), do: Enum.reduce(mempool, 0, fn {_h, txs}, acc -> acc + length(txs) end)
end
