defmodule BeamBft.Network.ChaosRouter do
  @moduledoc """
  Deterministic discrete-event network chaos.

  Unlike a live TCP/UDP mesh, delivery decisions here are **pure functions of a
  seed**, so a full chaotic run — asymmetric partitions, message drops, packet
  reordering, and Byzantine equivocation — is bit-for-bit reproducible. Every
  delivery derives a fresh sub-seed from `(seed, from, to, phase)` which keeps the
  whole simulation deterministic without having to thread mutable PRNG state.

  The router is driven through the `BeamBft.Network.Transport` behaviour by the
  deterministic simulator and (for the live OTP path) by a small wrapper process.
  """

  @type group :: MapSet.t()
  @type t :: %__MODULE__{
          seed: integer(),
          partition: [group()],
          drop_prob: float(),
          equivocators: MapSet.t(),
          reorder: boolean()
        }

  defstruct seed: 42,
            partition: [],
            drop_prob: 0.0,
            equivocators: MapSet.new(),
            reorder: true

  @doc "Builds a router from a keyword/map of options."
  @spec new(map() | keyword()) :: t()
  def new(opts) do
    opts = Map.new(opts)

    %__MODULE__{
      seed: Map.get(opts, :seed, 42),
      partition: Map.get(opts, :partition, []),
      drop_prob: Map.get(opts, :drop_prob, 0.0),
      equivocators: opts |> Map.get(:equivocators, []) |> List.wrap() |> MapSet.new(),
      reorder: Map.get(opts, :reorder, true)
    }
  end

  @doc "True if `from` and `to` sit in two different partition groups."
  @spec isolated?(t(), term(), term()) :: boolean()
  def isolated?(%__MODULE__{partition: partition}, from, to) do
    gf = group(partition, from)
    gt = group(partition, to)

    gf != nil && gt != nil && gf != gt
  end

  @doc "Deterministically decides whether `from->to` message at `phase` is dropped."
  @spec drop?(t(), term(), term(), term()) :: boolean()
  def drop?(%__MODULE__{drop_prob: p}, _from, _to, _phase) when p <= 0.0, do: false

  def drop?(%__MODULE__{seed: seed, drop_prob: p}, from, to, phase) do
    r = derived_uniform(seed, from, to, phase)
    r < p
  end

  @doc """
  Deterministically shuffles a list (simulated packet reordering).
  """
  @spec shuffle(t(), list(), term()) :: list()
  def shuffle(%__MODULE__{reorder: false}, list, _phase), do: list

  def shuffle(%__MODULE__{seed: seed, reorder: true}, list, phase) do
    {:ok, arr} = :array.from_list(list)
    n = length(list)

    # Seed the process PRNG once; the subsequent :rand.uniform/1 calls are the
    # only PRNG activity inside this function, keeping the permutation deterministic.
    :rand.seed(:exsss, {rem(seed, 2_000_000_000), :erlang.phash2(list, phase), phase})

    arr =
      Enum.reduce(0..max(n - 1, 0), arr, fn i, a ->
        j = :rand.uniform(i + 1) - 1
        vi = :array.get(i, a)
        vj = :array.get(j, a)
        a |> :array.set(i, vj) |> :array.set(j, vi)
      end)

    for i <- 0..(n - 1), do: :array.get(i, arr)
  end

  defp derived_uniform(seed, from, to, phase) do
    digest = :crypto.hash(:sha256, :erlang.term_to_binary({seed, from, to, phase}))
    rem(:binary.decode_unsigned(digest), 10_000) / 10_000
  end

  defp group(partition, id) do
    Enum.find_index(partition, &MapSet.member?(&1, id))
  end
end

defmodule BeamBft.Network.Transport do
  @moduledoc """
  Behaviour abstracting a real transport from the deterministic simulator router.

  A real deployment implements these callbacks over TCP/UDP; the in-repo
  `ChaosRouter` implements them over a seedable discrete-event queue so tests can
  run deterministically.
  """

  @type router :: BeamBft.Network.ChaosRouter.t()
  @type addr :: term()
  @type message_type :: :proposal | :prevote | :precommit | :commit

  @callback deliver(router(), addr(), addr(), message_type(), term()) ::
              :ok | {:error, term()}
  @callback broadcast(router(), addr(), message_type(), term()) :: :ok
end
