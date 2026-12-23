defmodule BeamBft.State.DeltaCRDT do
  @moduledoc """
  Convergence-friendly conflict-free replicated data types (CRDTs) with a
  causal `DotContext`.

  The module implements two delta-state CRDTs whose `join/2` operator is a true
  join-semilattice meet, i.e. it satisfies for every state `A, B, C`:

      # Commutativity
      join(A, B) === join(B, A)
      # Associativity
      join(join(A, B), C) === join(A, join(B, C))
      # Idempotency
      join(A, A) === A

  These laws (checked algebraically over 500 randomized causal histories in
  `test/crdt_semilattice_test.exs`) are what allow replicas to merge in any order
  and converge to a unique least-upper-bound state, which is the foundation for
  conflict-free edge reads alongside the linearizable consensus path.
  """

  defmodule DotContext do
    @moduledoc """
    A causal context: a version vector plus a full 'dot cloud'.

      * version vector `vclock: %{replica => seq}` — the highest sequence
        observed per replica (not necessarily contiguous);
      * cloud: a set of all observed dots `{replica, seq}` — the causal history.

    Joining two contexts merges both components (per-replica max for the vector,
    set union for the cloud), which is itself a join-semilattice.
    """
    @type dot :: {term(), pos_integer()}
    @type t :: %__MODULE__{vclock: %{term() => pos_integer()}, cloud: MapSet.t()}

    @enforce_keys [:vclock, :cloud]
    defstruct vclock: %{}, cloud: MapSet.new()

    def new, do: %__MODULE__{vclock: %{}, cloud: MapSet.new()}

    @doc "Fires the next event dot for `replica`."
    @spec next_dot(t(), term()) :: {dot(), t()}
    def next_dot(%__MODULE__{vclock: vv} = ctx, replica) do
      seq = Map.get(vv, replica, 0) + 1
      dot = {replica, seq}
      {dot, %{ctx | vclock: Map.put(vv, replica, seq), cloud: MapSet.put(ctx.cloud, dot)}}
    end

    @spec add_dot(t(), dot()) :: t()
    def add_dot(%__MODULE__{vclock: vv, cloud: cloud}, {replica, seq} = dot) do
      vv = Map.update(vv, replica, seq, &max(&1, seq))
      %__MODULE__{vclock: vv, cloud: MapSet.put(cloud, dot)}
    end

    @spec join(t(), t()) :: t()
    def join(%__MODULE__{vclock: a, cloud: ac}, %__MODULE__{vclock: b, cloud: bc}) do
      %__MODULE__{
        vclock: merge_max(a, b),
        cloud: MapSet.union(ac, bc)
      }
    end

    defp merge_max(a, b) do
      Map.keys(a)
      |> Enum.concat(Map.keys(b))
      |> Enum.uniq()
      |> Map.new(&{&1, max(Map.get(a, &1, 0), Map.get(b, &1, 0))})
    end
  end

  defmodule AWORSet do
    @moduledoc """
    Add-Wins Observed-Remove Set.

    State: per-element maps of add-dots (`adds`) and removal-tombstones
    (`removes`). An element is present iff it has at least one add-dot that is
    not tombstoned. A remove only tombstones dots already observed locally, so a
    *concurrent* add (whose dot appears in neither context) always wins — hence
    'add-wins'. This resolves concurrent add/remove anomalies without timestamps.
    """
    alias BeamBft.State.DeltaCRDT
    alias BeamBft.State.DeltaCRDT.DotContext

    @type t :: %__MODULE__{
            ctx: DotContext.t(),
            adds: %{term() => MapSet.t()},
            removes: %{term() => MapSet.t()}
          }

    @enforce_keys [:ctx, :adds, :removes]
    defstruct ctx: DotContext.new(), adds: %{}, removes: %{}

    @spec new() :: t()
    def new, do: %__MODULE__{ctx: DotContext.new(), adds: %{}, removes: %{}}

    @doc "Adds `element` as new from `replica` (fresh dot)."
    @spec add(t(), term(), term()) :: t()
    def add(%__MODULE__{} = set, replica, element) do
      {dot, ctx} = DotContext.next_dot(set.ctx, replica)
      adds = Map.update(set.adds, element, MapSet.new([dot]), &MapSet.put(&1, dot))
      %__MODULE__{set | ctx: ctx, adds: adds}
    end

    @doc "Observed-remove: tombstones all locally observed dots for `element`."
    @spec remove(t(), term()) :: t()
    def remove(%__MODULE__{} = set, element) do
      observed = Map.get(set.adds, element, MapSet.new())
      removes = Map.update(set.removes, element, observed, &MapSet.union(&1, observed))
      %__MODULE__{set | removes: removes}
    end

    @spec member?(t(), term()) :: boolean()
    def member?(%__MODULE__{} = set, element) do
      live(set, element) |> MapSet.size() > 0
    end

    @spec elements(t()) :: MapSet.t()
    def elements(%__MODULE__{} = set) do
      set.adds
      |> Map.keys()
      |> MapSet.new()
      |> MapSet.filter(&(live(set, &1) |> MapSet.size() > 0))
    end

    @doc "Live (non-tombstoned) dots for an element."
    @spec live(t(), term()) :: MapSet.t()
    def live(%__MODULE__{adds: adds, removes: removes}, element) do
      MapSet.difference(
        Map.get(adds, element, MapSet.new()),
        Map.get(removes, element, MapSet.new())
      )
    end

    @spec join(t(), t()) :: t()
    def join(%__MODULE__{} = a, %__MODULE__{} = b) do
      %__MODULE__{
        ctx: DotContext.join(a.ctx, b.ctx),
        adds: DeltaCRDT.union_maps(a.adds, b.adds),
        removes: DeltaCRDT.union_maps(a.removes, b.removes)
      }
    end
  end

  defmodule PNCounter do
    @moduledoc """
    Positive-Negative counter: a grow-only counter pair `(p, n)` whose value is
    `sum(p) - sum(n)`. Concurrent increments on *distinct* replicas sum cleanly
    because each replica only ever mutates its own bucket; the join merges
    per-replica buckets by their maximum (monotonic per replica).
    """
    alias BeamBft.State.DeltaCRDT
    alias BeamBft.State.DeltaCRDT.DotContext

    @type t :: %__MODULE__{
            ctx: DotContext.t(),
            p: %{term() => integer()},
            n: %{term() => integer()}
          }

    @enforce_keys [:ctx, :p, :n]
    defstruct ctx: DotContext.new(), p: %{}, n: %{}

    @spec new() :: t()
    def new, do: %__MODULE__{ctx: DotContext.new(), p: %{}, n: %{}}

    @spec increment(t(), term()) :: t()
    def increment(%__MODULE__{} = c, replica), do: bump(c, :p, replica, +1)

    @spec decrement(t(), term()) :: t()
    def decrement(%__MODULE__{} = c, replica), do: bump(c, :n, replica, +1)

    defp bump(%__MODULE__{} = c, kind, replica, delta) do
      {_dot, ctx} = DotContext.next_dot(c.ctx, replica)
      current = Map.get(c, kind)
      bucket = Map.update(current, replica, delta, &(&1 + delta))

      c
      |> Map.put(:ctx, ctx)
      |> Map.put(kind, bucket)
    end

    @spec value(t()) :: integer()
    def value(%__MODULE__{p: p, n: n}),
      do: Map.values(p) |> Enum.sum() |> Kernel.-(Enum.sum(Map.values(n)))

    @spec join(t(), t()) :: t()
    def join(%__MODULE__{} = a, %__MODULE__{} = b) do
      %__MODULE__{
        ctx: DotContext.join(a.ctx, b.ctx),
        p: DeltaCRDT.merge_max(a.p, b.p),
        n: DeltaCRDT.merge_max(a.n, b.n)
      }
    end
  end

  defmodule GCounter do
    @moduledoc """
    Grow-Only Counter: each replica keeps a monotone per-replica count; the value
    is the sum over replicas. Join merges per-replica counts by their maximum, a
    join-semilattice (commutative, associative, idempotent).
    """
    alias BeamBft.State.DeltaCRDT

    @type t :: %__MODULE__{counters: %{term() => non_neg_integer()}}
    defstruct counters: %{}

    @spec new() :: t()
    def new, do: %__MODULE__{}

    @spec increment(t(), term()) :: t()
    def increment(%__MODULE__{counters: c} = g, replica),
      do: %{g | counters: Map.update(c, replica, 1, &(&1 + 1))}

    @spec value(t()) :: non_neg_integer()
    def value(%__MODULE__{counters: c}), do: c |> Map.values() |> Enum.sum()

    @spec join(t(), t()) :: t()
    def join(%__MODULE__{counters: a}, %__MODULE__{counters: b}),
      do: %__MODULE__{counters: DeltaCRDT.merge_max(a, b)}
  end

  defmodule EWSet do
    @moduledoc """
    Observed-remove set where `add` re-marks an element (overriding a prior
    remove): the resolved set is `adds - removes`, merged by set union (a
    join-semilattice).
    """
    @type t :: %__MODULE__{adds: MapSet.t(), removes: MapSet.t()}
    defstruct adds: MapSet.new(), removes: MapSet.new()

    @spec new() :: t()
    def new, do: %__MODULE__{}

    @spec add(t(), term()) :: t()
    def add(%__MODULE__{} = s, element),
      do: %{s | adds: MapSet.put(s.adds, element), removes: MapSet.delete(s.removes, element)}

    @spec remove(t(), term()) :: t()
    def remove(%__MODULE__{} = s, element),
      do: %{s | adds: MapSet.delete(s.adds, element), removes: MapSet.put(s.removes, element)}

    @spec member?(t(), term()) :: boolean()
    def member?(%__MODULE__{} = s, element),
      do: MapSet.member?(s.adds, element) and not MapSet.member?(s.removes, element)

    @spec elements(t()) :: MapSet.t()
    def elements(%__MODULE__{} = s), do: MapSet.difference(s.adds, s.removes)

    @spec join(t(), t()) :: t()
    def join(%__MODULE__{} = a, %__MODULE__{} = b) do
      %__MODULE__{
        adds: MapSet.union(a.adds, b.adds),
        removes: MapSet.union(a.removes, b.removes)
      }
    end
  end

  defmodule LWWRegister do
    @moduledoc """
    Last-Write-Wins Register.

    Each observation has its unique event dot and a Lamport logical timestamp.
    A write advances the largest timestamp the register has observed, so it
    outranks every causally preceding write, regardless of replica identity.
    Concurrent writes are resolved by logical timestamp, then a deterministic
    order over serialized replica identifiers. This is not wall-clock order.

    Replica identifiers must be stable terms with one writer per identifier.
    The join takes the maximum logical clock, unions the observations and
    joins the causal context; each component is a join-semilattice.
    """
    alias BeamBft.State.DeltaCRDT.DotContext

    @type t :: %__MODULE__{ctx: DotContext.t(), entries: MapSet.t(), clock: non_neg_integer()}
    defstruct ctx: DotContext.new(), entries: MapSet.new(), clock: 0

    @spec new() :: t()
    def new, do: %__MODULE__{}

    @doc "Writes `value` as the new latest from `replica`."
    @spec set_value(t(), term(), term()) :: t()
    def set_value(%__MODULE__{} = r, replica, value) do
      {dot, ctx} = DotContext.next_dot(r.ctx, replica)
      clock = r.clock + 1
      %__MODULE__{r | ctx: ctx, clock: clock, entries: MapSet.put(r.entries, {clock, dot, value})}
    end

    @doc "The winning value in logical timestamp order, or `nil` before the first write."
    @spec value(t()) :: term() | nil
    def value(%__MODULE__{} = r) do
      case Enum.max_by(r.entries, &entry_order/1, fn -> nil end) do
        nil -> nil
        {_clock, _dot, value} -> value
      end
    end

    # Term ordering alone can compare distinct identifiers (1 and 1.0) as
    # equal. Deterministic external term encoding supplies a strict byte order.
    defp entry_order({clock, {replica, seq}, _value}) do
      {clock, :erlang.term_to_binary(replica, [:deterministic]), seq}
    end

    @spec join(t(), t()) :: t()
    def join(%__MODULE__{} = a, %__MODULE__{} = b) do
      %__MODULE__{
        ctx: DotContext.join(a.ctx, b.ctx),
        entries: MapSet.union(a.entries, b.entries),
        clock: max(a.clock, b.clock)
      }
    end
  end

  defmodule MVRegister do
    @moduledoc """
    Multi-Value Register: a write supersedes every value observed by the
    writer, regardless of which replica produced it. Concurrent, unobserved
    writes survive a join.

    Each entry is paired with its unique event dot. The causal context retains
    observed dots even after their values are removed. A dot present in the
    context but absent from the live store must not be resurrected by a stale
    snapshot. Each replica identifier must have a single writer that advances
    its own dot sequence.
    """
    alias BeamBft.State.DeltaCRDT.DotContext

    @type t :: %__MODULE__{ctx: DotContext.t(), values: MapSet.t()}
    defstruct ctx: DotContext.new(), values: MapSet.new()

    @spec new() :: t()
    def new, do: %__MODULE__{}

    @doc "Writes `value` from `replica`, discarding all observed values."
    @spec write(t(), term(), term()) :: t()
    def write(%__MODULE__{} = r, replica, value) do
      {dot, ctx} = DotContext.next_dot(r.ctx, replica)
      %__MODULE__{ctx: ctx, values: MapSet.new([{dot, value}])}
    end

    @doc "The set of live, maximally-concurrent values."
    @spec value(t()) :: MapSet.t()
    def value(%__MODULE__{} = r), do: MapSet.new(r.values, &elem(&1, 1))

    @spec join(t(), t()) :: t()
    def join(%__MODULE__{} = a, %__MODULE__{} = b) do
      values =
        MapSet.intersection(a.values, b.values)
        |> MapSet.union(unseen_by(a, b))
        |> MapSet.union(unseen_by(b, a))

      %__MODULE__{ctx: DotContext.join(a.ctx, b.ctx), values: values}
    end

    # A value known by the other context but missing from its live set
    # has been overwritten there. Use the actual observed dots rather than
    # the maximum sequence, which alone cannot distinguish causal gaps.
    defp unseen_by(a, b) do
      MapSet.filter(a.values, fn {dot, _value} ->
        not MapSet.member?(b.ctx.cloud, dot)
      end)
    end
  end

  defmodule LWWMap do
    @moduledoc """
    A compositional CRDT: a map from keys to `LWWRegister` values. Each key is an
    independent last-write-wins register, so the join runs per-key (a
    join-semilattice, since each `LWWRegister` is one). Useful for conflict-free
    edge reads of a record by field.
    """
    alias BeamBft.State.DeltaCRDT

    @type t :: %__MODULE__{registers: %{term() => DeltaCRDT.LWWRegister.t()}}
    defstruct registers: %{}

    @spec new() :: t()
    def new, do: %__MODULE__{}

    @doc "Writes `value` to `key` as the latest write from `replica`."
    @spec set(t(), term(), term(), term()) :: t()
    def set(%__MODULE__{} = m, key, replica, value) do
      reg = Map.get(m.registers, key, DeltaCRDT.LWWRegister.new())
      reg = DeltaCRDT.LWWRegister.set_value(reg, replica, value)
      %__MODULE__{m | registers: Map.put(m.registers, key, reg)}
    end

    @doc "Returns the resolved value for `key`, or `nil` if absent."
    @spec get(t(), term()) :: term() | nil
    def get(%__MODULE__{} = m, key) do
      case Map.get(m.registers, key) do
        nil -> nil
        reg -> DeltaCRDT.LWWRegister.value(reg)
      end
    end

    @doc "The resolved record: `%{key => value}`."
    @spec value(t()) :: map()
    def value(%__MODULE__{} = m) do
      Map.new(m.registers, fn {key, reg} -> {key, DeltaCRDT.LWWRegister.value(reg)} end)
    end

    @spec join(t(), t()) :: t()
    def join(%__MODULE__{} = a, %__MODULE__{} = b) do
      keys = (Map.keys(a.registers) ++ Map.keys(b.registers)) |> Enum.uniq()

      registers =
        Map.new(keys, fn key ->
          ra = Map.get(a.registers, key, DeltaCRDT.LWWRegister.new())
          rb = Map.get(b.registers, key, DeltaCRDT.LWWRegister.new())
          {key, DeltaCRDT.LWWRegister.join(ra, rb)}
        end)

      %__MODULE__{registers: registers}
    end
  end

  defmodule ORMap do
    @moduledoc """
    An observed-remove map: an `EWSet` of keys plus a `LWWRegister` per present
    key. `put/4` re-marks the key and writes its value; `remove/2` deletes the
    key. The join composes the key set and the per-key registers, so it is a
    join-semilattice.
    """
    alias BeamBft.State.DeltaCRDT

    @type t :: %__MODULE__{
            keys: DeltaCRDT.EWSet.t(),
            registers: %{term() => DeltaCRDT.LWWRegister.t()}
          }

    defstruct keys: DeltaCRDT.EWSet.new(), registers: %{}

    @spec new() :: t()
    def new, do: %__MODULE__{}

    @doc "Writes `value` at `key` (re-marking it) from `replica`."
    @spec put(t(), term(), term(), term()) :: t()
    def put(%__MODULE__{} = m, key, replica, value) do
      keys = DeltaCRDT.EWSet.add(m.keys, key)
      reg = Map.get(m.registers, key, DeltaCRDT.LWWRegister.new())
      reg = DeltaCRDT.LWWRegister.set_value(reg, replica, value)
      %__MODULE__{m | keys: keys, registers: Map.put(m.registers, key, reg)}
    end

    @doc "Removes `key` from the map."
    @spec remove(t(), term()) :: t()
    def remove(%__MODULE__{} = m, key),
      do: %__MODULE__{m | keys: DeltaCRDT.EWSet.remove(m.keys, key)}

    @doc "The resolved value at `key`, or `nil` if absent."
    @spec get(t(), term()) :: term() | nil
    def get(%__MODULE__{} = m, key) do
      if DeltaCRDT.EWSet.member?(m.keys, key) do
        case Map.get(m.registers, key) do
          nil -> nil
          reg -> DeltaCRDT.LWWRegister.value(reg)
        end
      end
    end

    @doc "The resolved map (`%{key => value}`) over present keys."
    @spec value(t()) :: map()
    def value(%__MODULE__{} = m) do
      m.registers
      |> Enum.filter(fn {key, _} -> DeltaCRDT.EWSet.member?(m.keys, key) end)
      |> Map.new(fn {key, reg} -> {key, DeltaCRDT.LWWRegister.value(reg)} end)
    end

    @spec join(t(), t()) :: t()
    def join(%__MODULE__{} = a, %__MODULE__{} = b) do
      keys = DeltaCRDT.EWSet.join(a.keys, b.keys)

      registers =
        (Map.keys(a.registers) ++ Map.keys(b.registers))
        |> Enum.uniq()
        |> Map.new(fn key ->
          ra = Map.get(a.registers, key, DeltaCRDT.LWWRegister.new())
          rb = Map.get(b.registers, key, DeltaCRDT.LWWRegister.new())
          {key, DeltaCRDT.LWWRegister.join(ra, rb)}
        end)

      %__MODULE__{keys: keys, registers: registers}
    end
  end

  @doc "Joins two CRDT values of the same kind."
  @spec join(
          DotContext.t()
          | AWORSet.t()
          | PNCounter.t()
          | GCounter.t()
          | EWSet.t()
          | LWWRegister.t()
          | MVRegister.t()
          | LWWMap.t()
          | ORMap.t(),
          DotContext.t()
          | AWORSet.t()
          | PNCounter.t()
          | GCounter.t()
          | EWSet.t()
          | LWWRegister.t()
          | MVRegister.t()
          | LWWMap.t()
          | ORMap.t()
        ) :: term()
  def join(%DotContext{} = a, %DotContext{} = b), do: DotContext.join(a, b)
  def join(%AWORSet{} = a, %AWORSet{} = b), do: AWORSet.join(a, b)
  def join(%PNCounter{} = a, %PNCounter{} = b), do: PNCounter.join(a, b)
  def join(%GCounter{} = a, %GCounter{} = b), do: GCounter.join(a, b)
  def join(%EWSet{} = a, %EWSet{} = b), do: EWSet.join(a, b)
  def join(%LWWRegister{} = a, %LWWRegister{} = b), do: LWWRegister.join(a, b)
  def join(%MVRegister{} = a, %MVRegister{} = b), do: MVRegister.join(a, b)
  def join(%LWWMap{} = a, %LWWMap{} = b), do: LWWMap.join(a, b)
  def join(%ORMap{} = a, %ORMap{} = b), do: ORMap.join(a, b)

  @doc "Applies a delta into a base state (equivalent to a join)."
  @spec apply_delta(term(), term()) :: term()
  def apply_delta(base, delta), do: join(base, delta)

  def union_maps(a, b) do
    Enum.reduce(Map.keys(a) ++ Map.keys(b), %{}, fn k, acc ->
      Map.put(acc, k, MapSet.union(Map.get(a, k, MapSet.new()), Map.get(b, k, MapSet.new())))
    end)
  end

  def merge_max(a, b) do
    Enum.reduce(Map.keys(a) ++ Map.keys(b), %{}, fn k, acc ->
      Map.put(acc, k, max(Map.get(a, k, 0), Map.get(b, k, 0)))
    end)
  end
end
