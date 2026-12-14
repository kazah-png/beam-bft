defmodule BeamBft.Consensus.TCPCluster do
  @moduledoc """
  Executes full consensus rounds where every protocol message is exchanged over
  the real `TCPTransport` between `TCPValidator` nodes.

  An orchestrator drives the synchronous phases (`propose -> prevote -> precommit
  -> commit`) per height, but all delivery travels over TCP sockets: each node
  applies its own message locally (`apply_local`) and receives everyone else's by
  `drain`ing its TCP transport. This wires the three-phase BFT protocol onto a
  real network while keeping round ordering deterministic for testing. Byzantine
  equivocation, by contrast, is exercised on the pure deterministic `Engine`.
  """

  alias BeamBft.Consensus.{Validator, TCPValidator}
  alias BeamBft.Crypto.Auth

  @type result :: %{log: list(), history: list(), nodes: map()}

  @doc """
  Boots `n` TCP-connected validators and runs consensus over all heights in
  `mempool`. Returns the committed log, the operation history and the node PIDs.
  """
  @spec run(pos_integer(), map(), keyword()) :: result()
  def run(n, mempool, opts \\ []) do
    max_rounds = Keyword.get(opts, :max_rounds, n + 8)
    drop = drop_predicate(Keyword.get(opts, :drop_prob, 0.0), Keyword.get(opts, :seed, 7))
    by_id = start_mesh(n, mempool)

    mempool
    |> Map.keys()
    |> Enum.sort()
    |> Enum.each(&run_rounds(by_id, n, &1, 0, max_rounds, drop))

    v0 = TCPValidator.state(by_id[0])
    %{log: Validator.committed_log(v0), history: Validator.history(v0), nodes: by_id}
  end

  # -- Bootstrapping ---------------------------------------------------------

  defp start_mesh(n, mempool) do
    keys = for i <- 0..(n - 1), do: {i, Auth.keypair()}
    validators = Map.new(keys, fn {i, k} -> {i, %{pubkey: k.public, name: "validator-#{i}"}} end)

    by_id =
      Map.new(keys, fn {i, k} ->
        state = Validator.new_node(i, n, validators, k.secret, mempool)
        {:ok, node} = TCPValidator.start_link(state)
        {i, node}
      end)

    ports = Map.new(by_id, fn {i, node} -> {i, TCPValidator.port(node)} end)

    Enum.each(by_id, fn {i, node} ->
      Enum.each(ports, fn {j, port} ->
        if i != j, do: TCPValidator.connect(node, j, {127, 0, 0, 1}, port)
      end)
    end)

    by_id
  end

  # -- Rounds ----------------------------------------------------------------

  defp run_rounds(_by_id, _n, _height, round, max_rounds, _drop) when round >= max_rounds,
    do: raise("BEAM-BFT liveness violation: no TCP commit after #{max_rounds} rounds")

  defp run_rounds(by_id, n, height, round, max_rounds, drop) do
    proposer = Validator.proposer(height, round, n)

    proposal = Validator.build_proposal(TCPValidator.state(by_id[proposer]))
    phase(by_id, {proposer, {:proposal, proposal}}, drop)

    prevotes =
      Enum.map(by_id, fn {id, node} ->
        {id, {:prevote, Validator.prevote_for(TCPValidator.state(node))}}
      end)

    phase(by_id, prevotes, drop)

    precommits =
      Enum.map(by_id, fn {id, node} ->
        {_state, precommit} = Validator.precommit_for(TCPValidator.state(node))
        {id, {:precommit, precommit}}
      end)

    phase(by_id, precommits, drop)

    case find_commit(by_id) do
      :error ->
        Enum.each(by_id, fn {_id, node} -> TCPValidator.apply_local(node, :advance) end)
        run_rounds(by_id, n, height, round + 1, max_rounds, drop)

      block ->
        Enum.each(by_id, fn {_id, node} -> TCPValidator.apply_local(node, {:commit, block}) end)
        :committed
    end
  end

  # Delivers every `{from, envelope}` over TCP: the emitter applies its own
  # message locally and each peer receives it across the network.
  defp phase(by_id, {from, envelope}, drop), do: phase(by_id, [{from, envelope}], drop)

  defp phase(by_id, msgs, drop) do
    emitters = msgs |> Enum.map(&elem(&1, 0)) |> MapSet.new()
    single_emitter = MapSet.size(emitters) == 1

    Enum.each(msgs, fn {from_id, envelope} ->
      emitter = by_id[from_id]
      TCPValidator.apply_local(emitter, envelope)

      Enum.each(by_id, fn {to_id, _node} ->
        if to_id != from_id and not drop.(from_id, to_id) do
          TCPValidator.send(emitter, to_id, envelope)
        end
      end)
    end)

    Enum.each(by_id, fn {id, node} ->
      # A lone emitter received nothing over TCP this phase, so skip its drain
      # (avoids a pointless timeout); multi-emitter phases deliver to everyone.
      if single_emitter and MapSet.member?(emitters, id) do
        :ok
      else
        TCPValidator.drain(node)
      end
    end)
  end

  # Builds a deterministic drop predicate. To keep the decision reproducible and
  # independent of the order in which deliveries are attempted (the mesh sends
  # from several GenServers), each (from, to) pair is mapped to a stable hash
  # derived from the seed, and dropped whenever its hash percentile < prob.
  defp drop_predicate(prob, _seed) when prob <= 0, do: fn _a, _b -> false end

  defp drop_predicate(1.0, _seed), do: fn _a, _b -> true end

  defp drop_predicate(prob, seed) do
    threshold = trunc(prob * 100_000)

    fn from, to ->
      :erlang.phash2({:bbft, seed, from, to}) |> rem(100_000) < threshold
    end
  end

  # -- Commit detection ------------------------------------------------------

  defp find_commit(by_id) do
    Enum.find_value(by_id, :error, fn {_id, node} ->
      case Validator.committed?(TCPValidator.state(node)) do
        {:ok, hash} -> find_block(by_id, hash) || nil
        :error -> nil
      end
    end)
  end

  defp find_block(by_id, hash) do
    Enum.find_value(by_id, nil, fn {_id, node} ->
      state = TCPValidator.state(node)

      if state.proposal_valid and state.proposal != nil and state.proposal.block.hash == hash do
        state.proposal.block
      end
    end)
  end
end
