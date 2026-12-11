defmodule BeamBft.TestSupport do
  @moduledoc false
  # Deterministic helpers shared by the verification suites.

  alias BeamBft.Consensus.Block

  @doc "Builds a `Transaction` from an `{op, key, value}` triplet."
  @spec tx(String.t(), atom(), atom(), term(), term(), non_neg_integer()) :: Block.Transaction.t()
  def tx(id, client, op, key, value, ts) do
    args = if is_nil(value), do: {key}, else: {key, value}

    %Block.Transaction{
      id: id,
      client: client,
      op: op,
      args: args,
      nonce: 0,
      timestamp: ts
    }
  end

  @doc "Builds a mempool with `n_heights` heights, two deterministic operations each."
  @spec mempool(pos_integer()) :: %{pos_integer() => [Block.Transaction.t()]}
  def mempool(n_heights) when is_integer(n_heights) and n_heights > 0 do
    Map.new(1..n_heights, fn h ->
      txs = [
        tx("#{h}-1", :"c#{h}_1", :write, "key#{h}", h, h),
        tx("#{h}-2", :"c#{h}_2", :increment, "counter", nil, h + 1)
      ]

      {h, txs}
    end)
  end

  @doc "Chunks a flat list of transactions into a height-indexed mempool."
  @spec chunk_mempool([Block.Transaction.t()], pos_integer()) :: %{
          pos_integer() => [Block.Transaction.t()]
        }
  def chunk_mempool(txs, per_height) do
    txs
    |> Enum.chunk_every(per_height)
    |> Enum.with_index(1)
    |> Map.new(fn {chunk, h} -> {h, chunk} end)
  end
end
