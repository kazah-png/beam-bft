defmodule BeamBft.State.KVMachine do
  @moduledoc """
  A deterministic replicated state machine exposed to consensus clients.

  Supported operations form a tiny but useful key/value API with linearizable
  strong updates:

    * `{:write, key, value}`        — unconditional write
    * `{:read, key}`                — read latest committed value (or `nil`)
    * `{:cas, key, expected, new}`  — compare-and-swap, `:ok` or `:error`
    * `{:increment, key}`           — atomic increment of an integer counter

  `apply/2` is a pure function: given the same machine and the same ordered
  operation history it always yields the same result and the same `state_root/1`
  digest. This determinism is what lets f+1 overlapping honest validators
  independently recompute an identical post-commit state.
  """

  alias BeamBft.Crypto.Auth

  @type key :: term()
  @type value :: term()
  @type op ::
          {:write, key(), value()}
          | {:read, key()}
          | {:cas, key(), value(), value()}
          | {:increment, key()}

  @type result :: :ok | :error | {:ok, value()}
  @type t :: %__MODULE__{data: %{key() => value()}, version: %{key() => non_neg_integer()}}

  @enforce_keys [:data, :version]
  defstruct data: %{}, version: %{}

  @doc "Creates an empty machine."
  @spec new() :: t()
  def new, do: %__MODULE__{data: %{}, version: %{}}

  @doc "Applies `op`, returning `{updated_machine, result}`."
  @spec apply(t(), op()) :: {t(), result()}
  def apply(%__MODULE__{} = m, {:write, k, v}) do
    {put(m, k, v), :ok}
  end

  def apply(%__MODULE__{} = m, {:read, k}) do
    {m, {:ok, Map.get(m.data, k)}}
  end

  def apply(%__MODULE__{} = m, {:cas, k, expected, replacement}) do
    current = Map.get(m.data, k)

    if current == expected do
      {put(m, k, replacement), :ok}
    else
      {m, :error}
    end
  end

  def apply(%__MODULE__{} = m, {:increment, k}) do
    value = Map.get(m.data, k, 0) + 1
    {put(m, k, value), :ok}
  end

  @doc "Deterministic digest over the full committed state."
  @spec state_root(t()) :: binary()
  def state_root(%__MODULE__{} = m) do
    canonical =
      m.data
      |> Enum.sort_by(fn {k, _v} -> :erlang.term_to_binary(k) end)
      |> :erlang.term_to_binary()

    Auth.digest("kv", canonical)
  end

  @doc "Reads a value without mutating state (shortcut for the common query path)."
  @spec get(t(), key()) :: value()
  def get(%__MODULE__{data: d}, k), do: Map.get(d, k)

  defp put(%__MODULE__{data: d, version: v} = m, k, value) do
    %{m | data: Map.put(d, k, value), version: Map.put(v, k, Map.get(v, k, 0) + 1)}
  end
end
