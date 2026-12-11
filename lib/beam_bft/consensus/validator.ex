defmodule BeamBft.Consensus.Validator do
  @moduledoc """
  The validator state machine driving the three-phase Tendermint/PBFT-style
  consensus protocol.

  This module is deliberately a set of **pure functions over an immutable state**
  so that the exact same logic can run (a) inside OTP `GenServer` processes in a
  live cluster and (b) inside the deterministic discrete-event simulator used by
  the chaos/linearizability test-suite. The state transitions are:

      :new_height -> :propose -> :prevote -> :precommit -> :commit

  with Tendermint `lockedValue` / `validValue` locking rules, round-robin proposer
  selection, exponential round-timeout escalation and strict Byzantine
  equivocation detection on every signed message.
  """

  alias BeamBft.Consensus.{Block, Quorum, WAL}
  alias BeamBft.Crypto.Auth
  alias BeamBft.State.{DeltaCRDT, KVMachine}

  @empty_set MapSet.new()
  @empty_map %{}

  @type voted :: %{binary() => MapSet.t()}
  @type t :: %__MODULE__{}

  defstruct id: 0,
            n: 4,
            validators: @empty_map,
            pubkey: nil,
            secret: nil,
            height: 1,
            round: 0,
            proposal: nil,
            proposal_valid: false,
            prevotes: @empty_map,
            prevotes_nil: @empty_set,
            precommits: @empty_map,
            precommits_nil: @empty_set,
            locked_value: nil,
            locked_round: -1,
            valid_value: nil,
            valid_round: -1,
            log: [],
            kv: nil,
            prev_hash: nil,
            state_root: nil,
            mempool: @empty_map,
            seen: @empty_map,
            equivocators: @empty_set,
            evidence: [],
            history: [],
            wal_path: nil,
            crdt: nil

  @doc "Round-robin deterministic proposer selection: proposer(h, r) = (h + r) mod N."
  @spec proposer(pos_integer(), non_neg_integer(), pos_integer()) :: non_neg_integer()
  def proposer(height, round, n), do: rem(height + round, n)

  @doc "Builds a fresh validator node."
  @spec new_node(term(), pos_integer(), map(), binary(), map(), keyword()) :: t()
  def new_node(id, n, validators, secret, mempool, opts \\ []) do
    %__MODULE__{
      id: id,
      n: n,
      validators: validators,
      pubkey: validators[id].pubkey,
      secret: secret,
      kv: KVMachine.new(),
      prev_hash: genesis_hash(),
      state_root: KVMachine.state_root(KVMachine.new()),
      mempool: mempool,
      wal_path: Keyword.get(opts, :wal_path),
      crdt: if(Keyword.get(opts, :crdt, true), do: DeltaCRDT.AWORSet.new(), else: nil)
    }
  end

  @doc "The proposer of the current `(height, round)` — used by the driver."
  @spec current_proposer(t()) :: term()
  def current_proposer(%__MODULE__{} = s), do: proposer(s.height, s.round, s.n)

  # ---------------------------------------------------------------------------
  # Propose
  # ---------------------------------------------------------------------------

  @doc """
  If this node is the proposer for the current `(height, round)`, builds a block
  from its mempool and returns `{state, proposal}`; otherwise `{state, nil}`.
  """
  @spec propose(t()) :: {t(), Block.Proposal.t() | nil}
  def propose(%__MODULE__{id: id} = s) do
    if current_proposer(s) == id do
      {s, build_proposal(s)}
    else
      {s, nil}
    end
  end

  @doc "Builds (and signs) a proposal for the current height/round."
  @spec build_proposal(t()) :: Block.Proposal.t()
  def build_proposal(%__MODULE__{} = s) do
    txs = Map.get(s.mempool, s.height, [])

    {next_kv, _results} = apply_txs(s.kv, txs)
    next_root = KVMachine.state_root(next_kv)

    block = %Block.Block{
      height: s.height,
      round: s.round,
      proposer: s.id,
      transactions: txs,
      prev_hash: s.prev_hash,
      state_root: next_root,
      hash: nil
    }

    block = %{block | hash: Block.hash(block)}

    proposal = %Block.Proposal{
      height: s.height,
      round: s.round,
      proposer: s.id,
      block: block,
      signature: nil
    }

    payload = Block.proposal_signed(proposal)
    %{proposal | signature: Auth.sign(payload, s.secret)}
  end

  # ---------------------------------------------------------------------------
  # Message handling (shared by live GenServer and the deterministic simulator)
  # ---------------------------------------------------------------------------

  @doc "Ingests an incoming consensus message, updating local view & equivocation state."
  @spec handle(t(), {:proposal | :prevote | :precommit, term()}) :: {t(), list()}
  def handle(%__MODULE__{} = s, {:proposal, %Block.Proposal{} = p}) do
    pk = pubkey_for(s, p.proposer)

    cond do
      current_proposer(s) != p.proposer ->
        {s, []}

      pk == nil or not Auth.verify?(Block.proposal_signed(p), p.signature, pk) ->
        {s, []}

      not block_valid?(s, p.block) ->
        {s, []}

      true ->
        key = {:proposal, p.proposer, p.height, p.round}

        case Quorum.record_vote(Map.get(s.seen, key), p.block.hash, p) do
          :ok ->
            {s
             |> Map.put(:proposal, p)
             |> Map.put(:proposal_valid, true)
             |> note_seen(key, p.block.hash), []}

          {:seen, _same} ->
            {s, []}

          {:conflict, _a, _b} ->
            {slash_equivocation(s, p.proposer, :proposal, p),
             [{:evidence_emitted, equivocator: p.proposer, kind: :proposal}]}
        end
    end
  end

  def handle(%__MODULE__{} = s, {:prevote, %Block.Prevote{} = pv}) do
    pk = pubkey_for(s, pv.voter)

    if pk == nil or
         not Auth.verify?(
           Block.vote_signed(pv.height, pv.round, pv.voter, pv.block_hash),
           pv.signature,
           pk
         ) do
      {s, []}
    else
      key = {:prevote, pv.voter, pv.height, pv.round}

      case Quorum.record_vote(Map.get(s.seen, key), block_ref(pv), pv) do
        :ok ->
          {record_vote(s, :prevote, pv) |> note_seen(key, block_ref(pv)), []}

        {:seen, _same} ->
          {s, []}

        {:conflict, _a, _b} ->
          {slash_equivocation(s, pv.voter, :prevote, pv),
           [{:evidence_emitted, equivocator: pv.voter, kind: :prevote}]}
      end
    end
  end

  def handle(%__MODULE__{} = s, {:precommit, %Block.Precommit{} = pc}) do
    pk = pubkey_for(s, pc.voter)

    if pk == nil or
         not Auth.verify?(
           Block.vote_signed(pc.height, pc.round, pc.voter, pc.block_hash),
           pc.signature,
           pk
         ) do
      {s, []}
    else
      key = {:precommit, pc.voter, pc.height, pc.round}

      case Quorum.record_vote(Map.get(s.seen, key), pc.block_hash, pc) do
        :ok ->
          {record_vote(s, :precommit, pc) |> note_seen(key, pc.block_hash), []}

        {:seen, _same} ->
          {s, []}

        {:conflict, _a, _b} ->
          {slash_equivocation(s, pc.voter, :precommit, pc),
           [{:evidence_emitted, equivocator: pc.voter, kind: :precommit}]}
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Voting
  # ---------------------------------------------------------------------------

  @doc "Computes the prevote for the current round respecting locked-value safety."
  @spec prevote_for(t()) :: Block.Prevote.t()
  def prevote_for(%__MODULE__{} = s) do
    target =
      cond do
        not is_nil(s.locked_value) -> s.locked_value
        s.proposal_valid and s.proposal != nil -> s.proposal.block.hash
        true -> nil
      end

    %Block.Prevote{
      height: s.height,
      round: s.round,
      voter: s.id,
      block_hash: target,
      signature: sign_vote(s, target)
    }
  end

  @doc "Computes the precommit for the current round (locks on a valid polka)."
  @spec precommit_for(t()) :: {t(), Block.Precommit.t()}
  def precommit_for(%__MODULE__{} = s) do
    quorum = Quorum.quorum_size(s.n)

    case polka(s, quorum) do
      {:ok, target} when not is_nil(target) ->
        s = %{
          s
          | locked_value: target,
            locked_round: s.round,
            valid_value: target,
            valid_round: s.round
        }

        {s,
         %Block.Precommit{
           height: s.height,
           round: s.round,
           voter: s.id,
           block_hash: target,
           signature: sign_vote(s, target)
         }}

      _ ->
        {s,
         %Block.Precommit{
           height: s.height,
           round: s.round,
           voter: s.id,
           block_hash: nil,
           signature: sign_vote(s, nil)
         }}
    end
  end

  @doc "Returns `{:ok, block_hash}` if the node locally observes a `2f + 1` commit certificate."
  @spec committed?(t()) :: {:ok, binary()} | :error
  def committed?(%__MODULE__{} = s) do
    quorum = Quorum.quorum_size(s.n)

    case commit_cert(s, quorum) do
      {:ok, hash} when not is_nil(hash) -> {:ok, hash}
      _ -> :error
    end
  end

  @doc "Applies a committed block: WAL persist, deterministic SMR, height advance."
  @spec apply_commit(t(), Block.Block.t(), non_neg_integer()) :: t()
  def apply_commit(%__MODULE__{} = s, %Block.Block{} = block, now) do
    if s.wal_path, do: WAL.append(s.wal_path, Block.serialize(block))

    {kv, results} = apply_txs(s.kv, block.transactions)
    root = KVMachine.state_root(kv)
    history = record_history(s.history, block.transactions, results, now)

    %{
      s
      | kv: kv,
        state_root: root,
        log: s.log ++ [block],
        prev_hash: block.hash,
        height: s.height + 1,
        round: 0,
        proposal: nil,
        proposal_valid: false,
        prevotes: @empty_map,
        prevotes_nil: @empty_set,
        precommits: @empty_map,
        precommits_nil: @empty_set,
        locked_value: nil,
        locked_round: -1,
        valid_value: nil,
        valid_round: -1,
        history: history
    }
  end

  @doc "Advances to the next round without committing (exponential timeout escalation)."
  @spec advance_round(t()) :: t()
  def advance_round(%__MODULE__{} = s) do
    %{
      s
      | round: s.round + 1,
        proposal: nil,
        proposal_valid: false,
        prevotes: @empty_map,
        prevotes_nil: @empty_set,
        precommits: @empty_map,
        precommits_nil: @empty_set
    }
  end

  # ---------------------------------------------------------------------------
  # Introspection (used by tests & the demo)
  # ---------------------------------------------------------------------------

  @spec committed_log(t()) :: [Block.Block.t()]
  def committed_log(%__MODULE__{} = s), do: s.log

  @spec state_roots(t()) :: [binary()]
  def state_roots(%__MODULE__{} = s), do: Enum.map(s.log, & &1.state_root)

  @spec is_equivocator?(t()) :: boolean()
  def is_equivocator?(%__MODULE__{} = s), do: MapSet.size(s.equivocators) > 0

  @spec height(t()) :: pos_integer()
  def height(%__MODULE__{} = s), do: s.height

  @spec history(t()) :: list()
  def history(%__MODULE__{} = s), do: s.history

  @doc """
  Crash recovery: deterministically reapplies an already-committed block list to
  rebuild the replicated state machine, log and height after a crash.
  """
  @spec recover(t(), [Block.Block.t()]) :: t()
  def recover(%__MODULE__{} = s, blocks) do
    # Rebuild without re-appending to the WAL (the blocks already live there),
    # then restore the persistence path so the recovered node keeps writing.
    wal_path = s.wal_path

    recovered =
      Enum.reduce(blocks, %{s | wal_path: nil}, fn block, acc ->
        apply_commit(acc, block, length(acc.log) + 1)
      end)

    %{recovered | wal_path: wal_path}
  end

  @doc """
  Recovers state from the CRC32-verified write-ahead log. A node without a
  `wal_path` is returned unchanged; a truncated/corrupt WAL tail is discarded.
  """
  @spec recover_from_wal(t()) :: t()
  def recover_from_wal(%__MODULE__{wal_path: nil} = s), do: s

  def recover_from_wal(%__MODULE__{wal_path: path} = s) do
    blocks =
      case WAL.read(path) do
        {:ok, entries} -> Enum.map(entries, &Block.deserialize/1)
        {:truncated, entries, _} -> Enum.map(entries, &Block.deserialize/1)
      end

    recover(s, blocks)
  end

  # ---------------------------------------------------------------------------
  # Internal helpers
  # ---------------------------------------------------------------------------

  defp block_valid?(%__MODULE__{} = s, %Block.Block{} = b) do
    b.height == s.height and b.round == s.round and b.prev_hash == s.prev_hash
  end

  defp block_valid?(_s, _), do: false

  defp polka(%__MODULE__{prevotes: prevotes, n: _n}, quorum) do
    has_quorum =
      Enum.find(Enum.to_list(prevotes), fn {hash, ids} ->
        hash != nil and MapSet.size(ids) >= quorum
      end)

    case has_quorum do
      {hash, _ids} -> {:ok, hash}
      nil -> :error
    end
  end

  defp commit_cert(%__MODULE__{precommits: precommits}, quorum) do
    case Enum.find(Enum.to_list(precommits), fn {hash, ids} ->
           hash != nil and MapSet.size(ids) >= quorum
         end) do
      {hash, _ids} -> {:ok, hash}
      nil -> :error
    end
  end

  defp record_vote(%__MODULE__{} = s, :prevote, %Block.Prevote{block_hash: hash, voter: voter}) do
    %{s | prevotes: add_vote(s.prevotes, hash, voter)}
  end

  defp record_vote(%__MODULE__{} = s, :precommit, %Block.Precommit{block_hash: hash, voter: voter}) do
    %{s | precommits: add_vote(s.precommits, hash, voter)}
  end

  defp add_vote(map, nil, voter) do
    _ = voter
    map
  end

  defp add_vote(map, hash, voter) when is_binary(hash) do
    Map.update(map, hash, MapSet.new([voter]), &MapSet.put(&1, voter))
  end

  defp note_seen(%__MODULE__{seen: seen} = s, key, value) do
    %{s | seen: Map.put(seen, key, %{block_hash: value})}
  end

  defp slash_equivocation(%__MODULE__{} = s, id, kind, incoming) do
    pubkey = pubkey_for(s, id)

    evidence =
      Quorum.evidence(
        pubkey,
        s.height,
        s.round,
        kind,
        Map.get(s.seen, {:proposal, id, s.height, s.round}),
        incoming
      )

    %{
      s
      | equivocators: MapSet.put(s.equivocators, id),
        evidence: [evidence | s.evidence]
    }
    |> Map.put(:proposal_valid, false)
  end

  defp sign_vote(%__MODULE__{} = s, block_hash) do
    Auth.sign(Block.vote_signed(s.height, s.round, s.id, block_hash), s.secret)
  end

  defp block_ref(%Block.Prevote{block_hash: h}), do: h

  defp pubkey_for(%__MODULE__{validators: validators}, id) do
    case Map.get(validators, id) do
      nil -> nil
      %{pubkey: pk} -> pk
    end
  end

  defp apply_txs(kv, txs) do
    {kv, results} =
      Enum.reduce(txs, {kv, []}, fn tx, {acc_kv, acc_results} ->
        {next, result} = KVMachine.apply(acc_kv, kv_op(tx))
        {next, [{tx, result} | acc_results]}
      end)

    {kv, Enum.reverse(results)}
  end

  defp record_history(history, [], _results, _now), do: history

  defp record_history(history, txs, results, now) do
    entries =
      Enum.map(txs, fn tx ->
        {_tx, result} = List.keyfind(results, tx, 0, {tx, nil})
        %{client: tx.client, op: tx.op, args: tx.args, start: tx.timestamp, end: now, res: result}
      end)

    history ++ entries
  end

  defp kv_op(%Block.Transaction{op: op, args: args}) when is_tuple(args),
    do: List.to_tuple([op | Tuple.to_list(args)])

  defp kv_op(%Block.Transaction{op: op, args: args}), do: {op, args}

  defp genesis_hash, do: Auth.digest("genesis", <<0>>)
end
