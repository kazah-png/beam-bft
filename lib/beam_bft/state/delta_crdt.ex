defmodule BeamBft.State.DeltaCRDT do
  @moduledoc """
  Convergence-friendly conflict-free replicated data types (CRDTs) with a
  causal `DotContext`.

  The CRDT joins compute a least upper bound in their respective state
  orders. For valid states `A, B, C`, the join laws are:

      # Commutativity
      join(A, B) === join(B, A)
      # Associativity
      join(join(A, B), C) === join(A, join(B, C))
      # Idempotency
      join(A, A) === A

  Randomized tests in `test/crdt_semilattice_test.exs` check those laws;
  the causal register and map tests also exercise valid single-writer
  histories with delayed snapshots. The laws allow inflationary updates to
  converge under merges in any order. The legacy `EWSet` mark helper has
  a semilattice join but does not have inflationary local updates.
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
    *concurrent* add (whose dot was not observed by the remover) always wins —
    hence 'add-wins'. Replica identifiers must have a single writer.
    Whole-set clearing follows the same observed-remove rule: it tombstones
    known additions without resetting the context or losing concurrent adds.
    History is retained and is not compacted.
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

    @doc "Tombstones locally observed dots; removing an unseen element is a no-op."
    @spec remove(t(), term()) :: t()
    def remove(%__MODULE__{} = set, element) do
      observed = Map.get(set.adds, element, MapSet.new())

      if MapSet.size(observed) == 0 do
        set
      else
        removes = Map.update(set.removes, element, observed, &MapSet.union(&1, observed))
        %__MODULE__{set | removes: removes}
      end
    end

    @doc """
    Clears all locally observed elements without resetting causal history.
    Concurrent, unobserved additions survive a later join, and delayed
    snapshots cannot resurrect cleared dots. Clearing an empty set is a no-op.
    """
    @spec clear(t()) :: t()
    def clear(%__MODULE__{} = set) do
      Enum.reduce(Map.keys(set.adds), set, &remove(&2, &1))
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
    Replica identifiers must have a single writer, including for weighted
    updates. The causal clock counts nonzero update events, not their amounts.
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

    @doc "Increments a replica's positive bucket by one."
    @spec increment(t(), term()) :: t()
    def increment(%__MODULE__{} = c, replica), do: increment(c, replica, 1)

    @doc """
    Increments a replica's positive bucket by a nonnegative integer amount.
    Zero is an exact no-op; each positive amount allocates one causal dot,
    regardless of the quantity added.
    """
    @spec increment(t(), term(), non_neg_integer()) :: t()
    def increment(%__MODULE__{} = c, _replica, 0), do: c

    def increment(%__MODULE__{} = c, replica, amount)
        when is_integer(amount) and amount > 0,
        do: bump(c, :p, replica, amount)

    @doc "Increments a replica's negative bucket by one."
    @spec decrement(t(), term()) :: t()
    def decrement(%__MODULE__{} = c, replica), do: decrement(c, replica, 1)

    @doc """
    Increments a replica's negative bucket by a nonnegative integer amount.
    Zero is an exact no-op; each positive amount allocates one causal dot.
    """
    @spec decrement(t(), term(), non_neg_integer()) :: t()
    def decrement(%__MODULE__{} = c, _replica, 0), do: c

    def decrement(%__MODULE__{} = c, replica, amount)
        when is_integer(amount) and amount > 0,
        do: bump(c, :n, replica, amount)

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
    join-semilattice (commutative, associative, idempotent). A replica
    identifier must have a single writer, including for weighted updates.
    """
    alias BeamBft.State.DeltaCRDT

    @type t :: %__MODULE__{counters: %{term() => non_neg_integer()}}
    defstruct counters: %{}

    @spec new() :: t()
    def new, do: %__MODULE__{}

    @doc "Increments a replica's bucket by one."
    @spec increment(t(), term()) :: t()
    def increment(%__MODULE__{} = g, replica), do: increment(g, replica, 1)

    @doc "Increments a replica's bucket by a nonnegative integer; zero is a no-op."
    @spec increment(t(), term(), non_neg_integer()) :: t()
    def increment(%__MODULE__{} = g, _replica, 0), do: g

    def increment(%__MODULE__{counters: c} = g, replica, amount)
        when is_integer(amount) and amount > 0,
        do: %{g | counters: Map.update(c, replica, amount, &(&1 + amount))}

    @spec value(t()) :: non_neg_integer()
    def value(%__MODULE__{counters: c}), do: c |> Map.values() |> Enum.sum()

    @spec join(t(), t()) :: t()
    def join(%__MODULE__{counters: a}, %__MODULE__{counters: b}),
      do: %__MODULE__{counters: DeltaCRDT.merge_max(a, b)}
  end

  defmodule EWSet do
    @moduledoc """
    Legacy element-mark set: local add/remove operations replace the
    element's mark, and join unions both mark sets. The resolved set is
    `adds - removes`. The join is a semilattice but the local operations
    are not inflationary in that order. In particular a stale remove mark
    can mask a later add again. There are no event dots, so this is not an
    observed-remove CRDT. Use `AWORSet` for replicated add/remove semantics.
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
    Fetch distinguishes an unwritten register from a winning nil payload.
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

    @doc "Returns `{:ok, value}` for the winning write (including `nil`), or `:error` if unwritten."
    @spec fetch(t()) :: {:ok, term()} | :error
    def fetch(%__MODULE__{} = r) do
      case Enum.max_by(r.entries, &entry_order/1, fn -> nil end) do
        nil -> :error
        {_clock, _dot, value} -> {:ok, value}
      end
    end

    @doc "The winning value, or `nil` if unwritten. Use fetch to distinguish them."
    @spec value(t()) :: term() | nil
    def value(%__MODULE__{} = r) do
      case fetch(r) do
        {:ok, value} -> value
        :error -> nil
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
    writes survive a join. Clearing removes all locally observed values
    without introducing a value or discarding causal history.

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

    @doc "Clears all observed values, preserving the context and unobserved concurrent writes."
    @spec clear(t()) :: t()
    def clear(%__MODULE__{} = r), do: %__MODULE__{r | values: MapSet.new()}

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

  defmodule RWSet do
    @moduledoc """
    Remove-wins causal set composed from independent multi-value registers.

    Each element owns a register of add/remove marks. An update discards the
    marks it has observed and writes a fresh one. Concurrent unobserved marks
    survive; an element is present only when its live marks are all adds.
    Even removing an unseen element records a mark, so a concurrent add loses.
    An add that observes every outstanding remove can make the element present
    again. Delayed snapshots cannot resurrect superseded marks.

    Whole-set clearing writes a fresh remove mark at every known element,
    including an already absent element with retained history. Concurrent
    additions at those elements lose; wholly unseen keys remain independent.

    Dot sequences are scoped to each element's register; replica identifiers
    have a single writer. Histories are retained, not compacted. No changes
    to the existing add-wins set or legacy mark helper are required.
    """
    alias BeamBft.State.DeltaCRDT.MVRegister

    @type t :: %__MODULE__{entries: %{term() => MVRegister.t()}}
    defstruct entries: %{}

    @spec new() :: t()
    def new, do: %__MODULE__{}

    @doc "Adds an element, superseding all its locally observed marks."
    @spec add(t(), term(), term()) :: t()
    def add(%__MODULE__{} = set, replica, element), do: write(set, replica, element, :add)

    @doc "Removes an element, including recording a mark for an unseen element."
    @spec remove(t(), term(), term()) :: t()
    def remove(%__MODULE__{} = set, replica, element), do: write(set, replica, element, :remove)

    @doc """
    Writes a fresh remove mark at each locally known element, retaining its
    causal history. A concurrent add at a known key is masked, even if the
    key was already absent at clear time. A wholly unseen key is unaffected.
    Empty history is an exact no-op; clearing known keys allocates new marks.
    """
    @spec clear(t(), term()) :: t()
    def clear(%__MODULE__{entries: entries} = set, replica) do
      entries =
        Map.new(entries, fn {key, register} ->
          {key, MVRegister.write(register, replica, :remove)}
        end)

      %{set | entries: entries}
    end

    @spec member?(t(), term()) :: boolean()
    def member?(%__MODULE__{entries: entries}, element) do
      case Map.fetch(entries, element) do
        {:ok, register} -> MVRegister.value(register) === MapSet.new([:add])
        :error -> false
      end
    end

    @spec elements(t()) :: MapSet.t()
    def elements(%__MODULE__{} = set) do
      set.entries
      |> Map.keys()
      |> MapSet.new()
      |> MapSet.filter(&member?(set, &1))
    end

    @spec join(t(), t()) :: t()
    def join(%__MODULE__{} = a, %__MODULE__{} = b) do
      %__MODULE__{
        entries: Map.merge(a.entries, b.entries, fn _, x, y -> MVRegister.join(x, y) end)
      }
    end

    defp write(%__MODULE__{entries: entries} = set, replica, element, mark) do
      register = Map.get(entries, element, MVRegister.new())
      %{set | entries: Map.put(entries, element, MVRegister.write(register, replica, mark))}
    end
  end

  defmodule LWWMap do
    @moduledoc """
    A compositional CRDT: a map from keys to `LWWRegister` values. Each key is an
    independent last-write-wins register, so the join runs per-key (a
    join-semilattice, since each `LWWRegister` is one). Useful for conflict-free
    edge reads of a record by field. Fetch distinguishes absent keys from
    stored nil payloads, using the same read resolution as get and value.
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

    @doc "Returns `{:ok, value}` for a present key (including `nil`), or `:error` if absent."
    @spec fetch(t(), term()) :: {:ok, term()} | :error
    def fetch(%__MODULE__{} = m, key) do
      case Map.fetch(m.registers, key) do
        {:ok, reg} -> {:ok, DeltaCRDT.LWWRegister.value(reg)}
        :error -> :error
      end
    end

    @doc "Returns the value for `key`, or `nil` if absent. Use fetch to distinguish them."
    @spec get(t(), term()) :: term() | nil
    def get(%__MODULE__{} = m, key) do
      case fetch(m, key) do
        {:ok, value} -> value
        :error -> nil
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
    Add-wins observed-remove map with per-key last-write-wins values.

    A put allocates a fresh dot in the key's LWW register. A remove records
    only that key's locally observed put dots, including older observations.
    A concurrent put whose dot was not observed by the remove stays live.
    Clearing the map applies that same removal to every observed key.
    The winning value is selected from live observations only, in the same
    logical timestamp and deterministic tie-break order as `LWWRegister`.

    Registers retain their causal clocks and entries even when a key is
    absent, so re-insertion allocates a fresh event and delayed snapshots
    cannot resurrect removed observations. The join unions the per-key
    removal sets and joins the per-key registers. Replica identifiers must
    have one writer per key. History is not compacted; the prior key-mark
    struct representation has no serialized-state migration.
    """
    alias BeamBft.State.DeltaCRDT
    alias BeamBft.State.DeltaCRDT.LWWRegister

    @type t :: %__MODULE__{
            registers: %{term() => LWWRegister.t()},
            removed: %{term() => MapSet.t()}
          }

    defstruct registers: %{}, removed: %{}

    @spec new() :: t()
    def new, do: %__MODULE__{}

    @doc "Writes a new observation at `key` from `replica`."
    @spec put(t(), term(), term(), term()) :: t()
    def put(%__MODULE__{} = m, key, replica, value) do
      reg = Map.get(m.registers, key, LWWRegister.new())
      reg = LWWRegister.set_value(reg, replica, value)
      %__MODULE__{m | registers: Map.put(m.registers, key, reg)}
    end

    @doc "Removes every locally observed put of `key`; an unseen key is a no-op."
    @spec remove(t(), term()) :: t()
    def remove(%__MODULE__{} = m, key) do
      case Map.fetch(m.registers, key) do
        :error ->
          m

        {:ok, reg} ->
          observed = reg.ctx.cloud
          removed = Map.update(m.removed, key, observed, &MapSet.union(&1, observed))
          %__MODULE__{m | removed: removed}
      end
    end

    @doc """
    Clears all locally observed puts without resetting the per-key histories.
    Concurrent, unobserved puts survive, including puts at existing keys.
    """
    @spec clear(t()) :: t()
    def clear(%__MODULE__{} = m) do
      Enum.reduce(Map.keys(m.registers), m, &remove(&2, &1))
    end

    # Filter a transient read view, never drop history or logical time from
    # the stored register. Presence is independent of the payload (nil is
    # a legitimate value).
    defp live_register(m, key, reg) do
      removed = Map.get(m.removed, key, MapSet.new())

      entries =
        MapSet.reject(reg.entries, fn {_clock, dot, _value} ->
          MapSet.member?(removed, dot)
        end)

      if MapSet.size(entries) == 0, do: nil, else: %{reg | entries: entries}
    end

    @doc "Returns `{:ok, value}` for a live key (including `nil`), or `:error` if absent."
    @spec fetch(t(), term()) :: {:ok, term()} | :error
    def fetch(%__MODULE__{} = m, key) do
      with {:ok, reg} <- Map.fetch(m.registers, key),
           %LWWRegister{} = live <- live_register(m, key, reg) do
        {:ok, LWWRegister.value(live)}
      else
        _ -> :error
      end
    end

    @doc "The resolved live value at `key`, or `nil` if absent. Use fetch to distinguish them."
    @spec get(t(), term()) :: term() | nil
    def get(%__MODULE__{} = m, key) do
      case fetch(m, key) do
        {:ok, value} -> value
        :error -> nil
      end
    end

    @doc "The resolved map over keys with at least one live put."
    @spec value(t()) :: map()
    def value(%__MODULE__{} = m) do
      Enum.reduce(m.registers, %{}, fn {key, reg}, acc ->
        case live_register(m, key, reg) do
          nil -> acc
          live -> Map.put(acc, key, LWWRegister.value(live))
        end
      end)
    end

    @spec join(t(), t()) :: t()
    def join(%__MODULE__{} = a, %__MODULE__{} = b) do
      registers =
        Map.merge(a.registers, b.registers, fn _key, ra, rb ->
          LWWRegister.join(ra, rb)
        end)

      %__MODULE__{registers: registers, removed: DeltaCRDT.union_maps(a.removed, b.removed)}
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
          | RWSet.t()
          | LWWMap.t()
          | ORMap.t(),
          DotContext.t()
          | AWORSet.t()
          | PNCounter.t()
          | GCounter.t()
          | EWSet.t()
          | LWWRegister.t()
          | MVRegister.t()
          | RWSet.t()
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
  def join(%RWSet{} = a, %RWSet{} = b), do: RWSet.join(a, b)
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
