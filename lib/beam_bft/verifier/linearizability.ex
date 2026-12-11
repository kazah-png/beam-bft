defmodule BeamBft.Verifier.Spec do
  @moduledoc """
  Behaviour for the sequential implementation used as the reference model by the
  linearizability checker.
  """

  @callback init() :: term()
  @callback apply(term(), atom(), tuple()) :: {term(), term()}
end

defmodule BeamBft.Verifier.KVSpec do
  @moduledoc """
  Sequential key/value model (same semantics as `BeamBft.State.KVMachine`), used
  as the reference for linearizability verification of `write`/`read`/`cas`
  histories.
  """
  @behaviour BeamBft.Verifier.Spec

  alias BeamBft.State.KVMachine

  @impl true
  def init, do: KVMachine.new()

  @impl true
  def apply(machine, op, args) when is_tuple(args) do
    KVMachine.apply(machine, List.to_tuple([op | Tuple.to_list(args)]))
  end
end

defmodule BeamBft.Verifier.Linearizability do
  @moduledoc """
  An automated **linearizability** verifier in the tradition of Wing & Gong (1990)
  and Knossos.

  It takes a history of concurrent operations — either raw
  `{:invoke, client, op, args, time}` / `{:ok, client, res, time}` events or a
  list of operation maps `%{client, op, args, res, start, end}` — and searches
  (via memoized backtracking) for a single sequential order π such that:

    1. π is consistent with the realtime partial order  (`end(a) < start(b)` ⇒ a
       precedes b — no operation starts before a not-yet-completed predecessor),
    2. π respects per-client FIFO submission order,
    3. applying the sequential `Spec` along π reproduces, for every operation, the
       result that was actually observed by its client.

  If such a π exists the history is linearizable (`:ok`); otherwise the history
  exhibits stale reads, lost updates, or a broken comparison — i.e. it would
  admit a split-brain. Incomplete operations (invoked but never answered) are
  correctly ignored, as linearizability permits omitting failed/crashed calls.

  The search is pruned by memoising on `(set of placed ops, current model state)`;
  since the model is deterministic, two different orders that reach the same set
  and the same state are indistinguishable for the future.
  """

  @type time :: integer()
  @type event :: {:invoke, term(), atom(), tuple(), time()} | {:ok, term(), term(), time()}
  @type op :: %{
          client: term(),
          op: atom(),
          args: tuple(),
          res: term(),
          start: time(),
          end: time()
        }
  @type result :: :ok | {:error, term()}

  @doc """
  Verifies linearizability of an operation list against `spec` (a module
  implementing `BeamBft.Verifier.Spec`).
  """
  @spec check([op()], module()) :: result()
  def check(ops, spec_module) when is_list(ops) do
    result = linearization(ops, spec_module)

    case result do
      {:ok, _order} -> :ok
      :error -> {:error, :no_linearizable_order}
    end
  end

  @doc """
  Returns `{:ok, order}` and a witness sequential order when the history is
  linearizable, or `:error` otherwise.
  """
  @spec linearization([op()], module()) :: {:ok, list()} | :error
  def linearization(ops, spec_module) when is_list(ops) do
    ops = ops |> Enum.with_index() |> Enum.map(fn {o, i} -> Map.put(o, :seq, i) end)
    preds = Map.new(ops, &{&1.seq, predecessors(ops, &1)})
    placed = MapSet.new()
    visited = MapSet.new()
    go(ops, preds, placed, visited, spec_module, spec_module.init(), [])
  end

  @doc """
  Verifies a history given as raw invoke/return events.
  """
  @spec check_events([event()], module()) :: result()
  def check_events(events, spec_module) do
    events |> from_events() |> check(spec_module)
  end

  @doc "Convenience: `true` iff the history is linearizable."
  @spec linearizable?([op()], module()) :: boolean()
  def linearizable?(ops, spec_module), do: check(ops, spec_module) == :ok

  @doc """
  Converts a raw event history into a list of operation maps, dropping incomplete
  (never-answered) operations. Per-client FIFO order is preserved.
  """
  @spec from_events([event()]) :: [op()]
  def from_events(events) do
    events
    |> Enum.group_by(&client_of/1)
    |> Enum.flat_map(fn {client, evs} ->
      evs = Enum.sort_by(evs, &time_of/1)
      build_ops(client, evs)
    end)
  end

  # ---------------------------------------------------------------------------
  # Internal: predecessor graph + memoized DFS
  # ---------------------------------------------------------------------------

  defp predecessors(ops, o) do
    Enum.reduce(ops, MapSet.new(), fn p, acc ->
      if p.seq != o.seq and must_precede?(p, o), do: MapSet.put(acc, p.seq), else: acc
    end)
  end

  defp must_precede?(p, o) do
    # realtime: a completed op strictly precedes an op that starts after it ends
    # per-client FIFO invocation order
    p.end < o.start or
      (p.client == o.client and p.start < o.start)
  end

  defp go(ops, preds, placed, visited, spec, state, order) do
    remaining =
      Enum.filter(ops, fn o -> not MapSet.member?(placed, o.seq) end)

    if remaining == [] do
      {:ok, Enum.reverse(order)}
    else
      key = {MapSet.to_list(placed) |> Enum.sort(), phash(state)}

      if MapSet.member?(visited, key) do
        :error
      else
        visited = MapSet.put(visited, key)

        candidates =
          Enum.filter(remaining, fn o ->
            Enum.all?(preds[o.seq], &MapSet.member?(placed, &1))
          end)

        Enum.find_value(candidates, :error, fn o ->
          {next_state, result} = spec.apply(state, o.op, o.args)

          if result == o.res do
            case go(ops, preds, MapSet.put(placed, o.seq), visited, spec, next_state, [o | order]) do
              {:ok, ord} -> {:ok, ord}
              :error -> nil
            end
          end
        end)
      end
    end
  end

  defp phash(term), do: :erlang.phash2(term)

  defp client_of({:invoke, c, _, _, _}), do: c
  defp client_of({:ok, c, _, _}), do: c

  defp time_of({:invoke, _, _, _, t}), do: t
  defp time_of({:ok, _, _, t}), do: t

  defp build_ops(client, evs) do
    {ops, _queue} =
      Enum.reduce(evs, {[], :queue.new()}, fn
        {:invoke, _c, op, args, t}, {acc, q} ->
          pending = %{client: client, op: op, args: args, start: t}
          {acc, :queue.in(pending, q)}

        {:ok, _c, res, t}, {acc, q} ->
          case :queue.out(q) do
            {{:value, pend}, q2} ->
              op_map = %{
                client: client,
                op: pend.op,
                args: pend.args,
                start: pend.start,
                end: t,
                res: res
              }

              {[op_map | acc], q2}

            {:empty, _} ->
              {acc, q}
          end
      end)

    Enum.reverse(ops)
  end
end
