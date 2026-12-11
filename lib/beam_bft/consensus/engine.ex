defmodule BeamBft.Consensus.Engine do
  @moduledoc """
  The deterministic discrete-event driver for the validator state machine.

  The exact same pure `Validator` logic used by the live OTP cluster is here
  driven *synchronously, round by round*, by a scheduler that routes every
  message through the seedable `ChaosRouter`. Because the router's delivery
  decisions and the round order are both fully deterministic, a chaotic run is
  reproducible: the same `(seed, topology, fault model)` always yields the same
  committed log, the same state roots, and the same linearizability verdict.

  The engine also records a concurrent client operation history (invoke/return
  events with realtime windows) that can be handed to `BeamBft.Verifier.Linearizability`.
  """

  alias BeamBft.Consensus.{Block, Validator}
  alias BeamBft.Crypto.Auth
  alias BeamBft.Network.ChaosRouter

  @type run_result :: %{
          validators: map(),
          log: [Block.Block.t()],
          history: list(),
          evidence: list(),
          liveness: :ok | {:error, term()}
        }

  @doc """
  Runs the deterministic consensus from genesis to completion over all heights in
  `mempool` (keys are heights, values are transaction lists).

  Options: `:n` (default 4), `:mempool`, `:router`, `:byzantine` (list of ids),
  `:max_rounds` (default `n`).
  """
  @spec run(keyword()) :: run_result()
  def run(opts) do
    n = Keyword.get(opts, :n, 4)
    mempool = Keyword.get(opts, :mempool, %{})
    router = Keyword.get(opts, :router, ChaosRouter.new(%{}))
    byzantine = Keyword.get(opts, :byzantine, []) |> List.wrap()
    max_rounds = Keyword.get(opts, :max_rounds, n)

    state_map = build_nodes(n, mempool)
    clock = total_txs(mempool)

    {state_map, _clock} =
      do_heights(state_map, Enum.sort(Map.keys(mempool)), max_rounds, clock, router, byzantine)

    v0 = state_map |> Map.values() |> hd()

    %{
      validators: state_map,
      log: Validator.committed_log(v0),
      history: Validator.history(v0),
      evidence: Enum.flat_map(state_map, fn {_id, s} -> s.evidence end),
      liveness: :ok
    }
  end

  # ---------------------------------------------------------------------------
  # Node construction
  # ---------------------------------------------------------------------------

  defp build_nodes(n, mempool) do
    keys = for i <- 0..(n - 1), do: {i, Auth.keypair()}
    validators = Map.new(keys, fn {i, k} -> {i, %{pubkey: k.public, name: "validator-#{i}"}} end)

    Map.new(keys, fn {i, k} ->
      {i, Validator.new_node(i, n, validators, k.secret, mempool)}
    end)
  end

  defp total_txs(mempool) do
    Enum.reduce(mempool, 0, fn {_h, txs}, acc -> acc + length(txs) end)
  end

  # ---------------------------------------------------------------------------
  # Height / round loop
  # ---------------------------------------------------------------------------

  defp do_heights(state_map, [], _max_rounds, clock, _router, _byz), do: {state_map, clock}

  defp do_heights(state_map, [height | rest], max_rounds, clock, router, byz) do
    {state_map, clock, _} = do_rounds(state_map, height, 0, max_rounds, clock, router, byz)
    do_heights(state_map, rest, max_rounds, clock, router, byz)
  end

  defp do_rounds(_state_map, _h, round, max_rounds, _clock, _router, _byz)
       when round >= max_rounds do
    raise "BEAM-BFT liveness violation: no commit reached after #{max_rounds} rounds"
  end

  defp do_rounds(state_map, height, round, max_rounds, clock, router, byz) do
    ctx = %{router: router, byz: byz}
    state_map = propose_phase(state_map, height, round, ctx)

    prevotes = Enum.map(state_map, fn {id, s} -> {id, {:prevote, Validator.prevote_for(s)}} end)
    state_map = broadcast(state_map, prevotes, round, ctx)

    {state_map, precommits} =
      Enum.map_reduce(state_map, [], fn {id, s}, acc ->
        {s2, msg} = Validator.precommit_for(s)
        {{id, s2}, [{id, {:precommit, msg}} | acc]}
      end)

    state_map = broadcast(Map.new(state_map), Enum.reverse(precommits), round, ctx)

    case find_commit(state_map) do
      :error ->
        state_map = Map.new(state_map, fn {id, s} -> {id, Validator.advance_round(s)} end)
        do_rounds(state_map, height, round + 1, max_rounds, clock, router, byz)

      block ->
        txs_n = length(block.transactions)
        now = clock + 1

        state_map =
          Map.new(state_map, fn {id, s} -> {id, Validator.apply_commit(s, block, now)} end)

        {state_map, now + txs_n + 1, true}
    end
  end

  # ---------------------------------------------------------------------------
  # Propose phase (handles Byzantine equivocation)
  # ---------------------------------------------------------------------------

  defp propose_phase(state_map, height, round, ctx) do
    proposer = Validator.proposer(height, round, map_size(state_map))

    if proposer in ctx.byz do
      equivocate(state_map, proposer, round, ctx)
    else
      {state_map, proposal} =
        state_map
        |> Map.fetch!(proposer)
        |> Validator.propose()
        |> then(fn {s, p} -> {Map.put(state_map, proposer, s), p} end)

      case proposal do
        nil -> state_map
        _ -> broadcast(state_map, [{proposer, {:proposal, proposal}}], round, ctx)
      end
    end
  end

  defp equivocate(state_map, proposer, round, ctx) do
    proposer_state = state_map[proposer]
    {_, prop_a} = Validator.propose(proposer_state)
    prop_b = craft_equivocation(prop_a, proposer_state)

    ids = Map.keys(state_map) |> Enum.sort()

    # An equivocating proposer sends *both* conflicting proposals to every honest
    # validator. Each recipient that observes two different blocks for the same
    # (height, round, proposer) records an {EquivocationEvidence} and abstains.
    Enum.reduce(ids, state_map, fn id, acc ->
      receiver = Map.fetch!(acc, id)

      {r1, _} =
        if deliver?(ctx, proposer, id, round),
          do: Validator.handle(receiver, {:proposal, prop_a}),
          else: {receiver, []}

      {r2, _} =
        if deliver?(ctx, proposer, id, round),
          do: Validator.handle(r1, {:proposal, prop_b}),
          else: {r1, []}

      Map.put(acc, id, r2)
    end)
  end

  defp craft_equivocation(%Block.Proposal{} = prop, proposer_state) do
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

    %{proposal | signature: Auth.sign(Block.proposal_signed(proposal), proposer_state.secret)}
  end

  # ---------------------------------------------------------------------------
  # Delivery
  # ---------------------------------------------------------------------------

  defp broadcast(state_map, messages, round, ctx) do
    Enum.reduce(state_map, state_map, fn {receiver_id, rec}, acc ->
      new_rec =
        Enum.reduce(messages, rec, fn {from, msg}, r ->
          if deliver?(ctx, from, receiver_id, round) do
            {r2, _out} = Validator.handle(r, msg)
            r2
          else
            r
          end
        end)

      Map.put(acc, receiver_id, new_rec)
    end)
  end

  defp deliver?(%{router: router}, from, to, round) do
    not (ChaosRouter.isolated?(router, from, to) or
           ChaosRouter.drop?(router, from, to, {:round, round}))
  end

  # ---------------------------------------------------------------------------
  # Commit detection
  # ---------------------------------------------------------------------------

  defp find_commit(state_map) do
    Enum.find_value(state_map, :error, fn {_id, s} ->
      case Validator.committed?(s) do
        {:ok, hash} ->
          case find_block(state_map, hash) do
            nil -> nil
            block -> block
          end

        :error ->
          nil
      end
    end)
  end

  defp find_block(state_map, hash) do
    Enum.find_value(state_map, nil, fn {_id, s} ->
      if s.proposal_valid and s.proposal != nil and s.proposal.block.hash == hash do
        s.proposal.block
      end
    end)
  end
end
