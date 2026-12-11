defmodule BeamBft.Consensus.Quorum do
  @moduledoc """
  Quorum accounting and Byzantine equivocation detection.

  For a validator set of size `N = 3f + 1`, the required quorum is

      q(N) = floor(2N / 3) + 1 = 2f + 1

  The crucial safety fact (proved in `docs/CONSENSUS_SAFETY.md`) is that any two
  quorums `Q1`, `Q2` intersect in at least `f + 1 >= 1` validators:

      |Q1 ∩ Q2| >= q(N) + q(N) - N = 2(2f+1) - (3f+1) = f + 1 ≥ 1

  so no two *different* blocks can ever gather a `2f + 1` commit certificate at
  the same height. This module additionally verifies signatures strictly and
  detects when the same validator signs conflicting votes (equivocation).
  """

  alias BeamBft.Consensus.Block
  alias BeamBft.Crypto.Auth

  @spec quorum_size(pos_integer()) :: pos_integer()
  def quorum_size(n) when is_integer(n) and n > 0, do: div(2 * n, 3) + 1

  @spec fault_tolerance(pos_integer()) :: non_neg_integer()
  def fault_tolerance(n), do: div(n - 1, 3)

  @doc "Lower bound on the mandatory intersection between two quorums of size `n`."
  @spec minimum_intersection(pos_integer()) :: pos_integer()
  def minimum_intersection(n), do: 2 * quorum_size(n) - n

  @doc """
  Returns `{valid?, count, quorum}` for a list of `{pubkey, signature}` pairs
  over `payload`. `count` is the number of *distinct, cryptographically valid*
  signatures whose public key is actually in `validator_pubkeys`.
  """
  @spec assess_certificate([{binary(), binary()}], [binary()], binary()) ::
          {boolean(), non_neg_integer(), pos_integer()}
  def assess_certificate(signatures, validator_pubkeys, payload) do
    q = quorum_size(length(validator_pubkeys))

    valid =
      signatures
      |> Enum.filter(fn {pk, sig} ->
        pk in validator_pubkeys and Auth.verify?(payload, sig, pk)
      end)
      |> Enum.map(fn {pk, _sig} -> pk end)
      |> Enum.uniq()

    count = length(valid)
    {count >= q, count, q}
  end

  @doc "True when the supplied signatures form a valid `2f + 1` certificate over `payload`."
  @spec certificate_valid?(Block.CommitCertificate.t() | [tuple()], [binary()], binary()) ::
          boolean()
  def certificate_valid?(%{signatures: sigs}, validator_pubkeys, payload) when is_list(sigs) do
    {ok?, _count, _q} =
      assess_certificate(Enum.map(sigs, &{&1.pubkey, &1.signature}), validator_pubkeys, payload)

    ok?
  end

  def certificate_valid?(sigs, validator_pubkeys, payload) when is_list(sigs) do
    {ok?, _count, _q} = assess_certificate(sigs, validator_pubkeys, payload)
    ok?
  end

  @doc """
  Pure accumulator for equivocation detection: given the previously recorded vote
  observation for a `(kind, pubkey, height, round)` key and a new incoming block
  vote, returns:
    * `:ok`                            — no prior observation
    * `{:seen, same_hash}`             — exact reproduction (not equivocation)
    * `{:conflict, a, b}`              — proof of equivocation
  """
  @spec record_vote(term() | nil, term(), term()) ::
          :ok | {:seen, term()} | {:conflict, term(), term()}
  def record_vote(nil, _incoming, _ref), do: :ok

  def record_vote(%{block_hash: hash}, hash, _ref), do: {:seen, hash}

  def record_vote(observed, incoming, _ref) do
    incoming_hash = if is_map(incoming), do: Map.get(incoming, :block_hash), else: incoming
    {:conflict, Map.get(observed, :block_hash), incoming_hash}
  end

  @doc "Builds an immutable `EquivocationEvidence` proof for a detected double-vote."
  @spec evidence(binary(), non_neg_integer(), non_neg_integer(), atom(), term(), term()) ::
          Block.EquivocationEvidence.t()
  def evidence(pubkey, height, round, kind, first, second) do
    %Block.EquivocationEvidence{
      validator_pubkey: pubkey,
      height: height,
      round: round,
      kind: kind,
      first: first,
      second: second
    }
  end
end
