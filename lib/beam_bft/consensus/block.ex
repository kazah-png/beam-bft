defmodule BeamBft.Consensus.Block do
  @moduledoc """
  Immutable data structures at the heart of the consensus protocol: transactions,
  blocks, the three Tendermint-style vote messages and quorum certificates.

  All of these are plain immutable structs; cryptographic integrity is enforced
  by `BeamBft.Consensus.Quorum` and `BeamBft.Crypto.Auth`.
  """

  alias BeamBft.Crypto.Auth

  @type block_hash :: binary() | nil

  defmodule Transaction do
    @moduledoc "A single client submission against the replicated state machine."
    @enforce_keys [:id, :client, :op, :args]
    defstruct [:id, :client, :op, :args, :nonce, :timestamp]

    @type op :: :write | :read | :cas | :increment | :add | :remove
    @type t :: %__MODULE__{
            id: binary(),
            client: term(),
            op: op(),
            args: term(),
            nonce: non_neg_integer() | nil,
            timestamp: non_neg_integer() | nil
          }
  end

  defmodule Block do
    @moduledoc "A batch of transactions proposed at a given consensus height."
    @enforce_keys [:height, :round, :proposer, :transactions, :prev_hash, :state_root]
    defstruct [:height, :round, :proposer, :transactions, :prev_hash, :state_root, :hash]

    @type t :: %__MODULE__{
            height: pos_integer(),
            round: non_neg_integer(),
            proposer: term(),
            transactions: [Transaction.t()],
            prev_hash: binary(),
            state_root: binary(),
            hash: binary() | nil
          }
  end

  defmodule Proposal do
    @moduledoc "A signed proposal: the proposer's block for a (height, round)."
    @enforce_keys [:height, :round, :proposer, :block, :signature]
    defstruct [:height, :round, :proposer, :block, :signature]

    @type t :: %__MODULE__{}
  end

  defmodule Prevote do
    @moduledoc "A signed prevote for a block (or `nil` for 'no block yet')."
    @enforce_keys [:height, :round, :voter, :block_hash, :signature]
    defstruct [:height, :round, :voter, :block_hash, :signature]

    @type t :: %__MODULE__{}
  end

  defmodule Precommit do
    @moduledoc "A signed precommit for a block (or `nil`)."
    @enforce_keys [:height, :round, :voter, :block_hash, :signature]
    defstruct [:height, :round, :voter, :block_hash, :signature]

    @type t :: %__MODULE__{}
  end

  defmodule CommitCertificate do
    @moduledoc "A set of signed precommits constituting a `2f + 1` commit certificate."
    @enforce_keys [:height, :round, :block_hash, :signatures]
    defstruct [:height, :round, :block_hash, :signatures]

    @type signature_entry :: %{pubkey: binary(), signature: binary()}
    @type t :: %__MODULE__{signatures: [signature_entry()]}
  end

  defmodule EquivocationEvidence do
    @moduledoc """
    Immutable cryptographic proof that a validator signed two *conflicting*
    messages for the same (height, round, kind): double proposals, double prevotes
    or double precommits.
    """
    @enforce_keys [:validator_pubkey, :height, :round, :kind, :first, :second]
    defstruct [:validator_pubkey, :height, :round, :kind, :first, :second]

    @type t :: %__MODULE__{}
  end

  @doc "Computes the deterministic content hash of a block."
  @spec hash(Block.t()) :: binary()
  def hash(%Block{} = block) do
    tx_leaves = Enum.map(block.transactions, & &1.id)
    tx_root = Auth.merkle_root(tx_leaves)

    Auth.digest(
      "block",
      :erlang.term_to_binary(
        {block.height, block.proposer, tx_root, block.transactions, block.prev_hash,
         block.state_root}
      )
    )
  end

  @doc "Domain-tagged bytes that a proposer signs for a `Proposal`."
  @spec proposal_signed(Proposal.t()) :: binary()
  def proposal_signed(%Proposal{height: h, round: r, proposer: p, block: b}) do
    Auth.digest("proposal", :erlang.term_to_binary({h, r, p, b.hash}))
  end

  @doc "Domain-tagged bytes a validator signs for a `Prevote` or `Precommit`."
  @spec vote_signed(non_neg_integer(), non_neg_integer(), term(), block_hash) :: binary()
  def vote_signed(height, round, voter, block_hash) do
    Auth.digest("vote", :erlang.term_to_binary({height, round, voter, block_hash}))
  end

  @doc "Serialises a block body for the write-ahead log."
  @spec serialize(Block.t()) :: binary()
  def serialize(%Block{} = block), do: :erlang.term_to_binary(block)

  @doc "Rehydrates a block from `serialize/1` output."
  @spec deserialize(binary()) :: Block.t()
  def deserialize(bin), do: :erlang.binary_to_term(bin)
end
