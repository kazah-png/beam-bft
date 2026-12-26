defmodule BeamBft.CRDT.ORMapCausalTest do
  use ExUnit.Case, async: true

  alias BeamBft.State.DeltaCRDT
  alias BeamBft.State.DeltaCRDT.ORMap

  test "an observed remove suppresses every stale value but leaves other keys intact" do
    before = ORMap.new() |> ORMap.put(:x, :a, 1) |> ORMap.put(:other, :a, 10)
    latest = ORMap.put(before, :x, :b, 2)
    removed = ORMap.remove(latest, :x)

    for stale <- [before, latest, ORMap.new()] do
      assert ORMap.join(removed, stale) == removed
      assert DeltaCRDT.apply_delta(stale, removed) == removed
      assert ORMap.value(ORMap.join(removed, stale)) == %{other: 10}
    end

    assert ORMap.remove(removed, :x) == removed
    assert ORMap.remove(removed, :never_seen) == removed
  end

  test "an unseen concurrent put survives even when the deleted write was logically later" do
    high = Enum.reduce(1..10, ORMap.new(), &ORMap.put(&2, :x, :a, &1))
    low = ORMap.put(ORMap.new(), :x, :b, :unseen)
    merged = ORMap.join(high, low)
    assert ORMap.get(merged, :x) == 10

    removed = ORMap.remove(high, :x)
    # The old value had a higher clock, but it no longer participates.
    for result <- [ORMap.join(removed, low), ORMap.join(merged, removed)] do
      assert ORMap.value(result) == %{x: :unseen}
      assert ORMap.join(result, high) == result
      assert ORMap.value(ORMap.remove(result, :x)) == %{}
    end
  end

  test "reinserted keys and present nil values survive stale removals" do
    initial = ORMap.put(ORMap.new(), :x, :a, :old)
    removed = ORMap.remove(initial, :x)
    reinserted = ORMap.put(removed, :x, :a, nil)

    for stale <- [initial, removed] do
      assert ORMap.value(ORMap.join(reinserted, stale)) == %{x: nil}
      assert ORMap.join(stale, reinserted) == reinserted
    end

    absent = ORMap.remove(ORMap.new(), :y)
    concurrent = ORMap.put(ORMap.new(), :y, :a, 8)
    assert ORMap.value(ORMap.join(absent, concurrent)) == %{y: 8}
    assert ORMap.value(ORMap.remove(reinserted, :x)) == %{}
  end

  test "fetch distinguishes absent, removed, and present nil without changing get" do
    initial = ORMap.new() |> ORMap.put(1, :a, nil) |> ORMap.put(1.0, :a, false)
    assert ORMap.fetch(initial, 1) == {:ok, nil}
    assert ORMap.fetch(initial, 1.0) == {:ok, false}
    assert ORMap.fetch(initial, :absent) == :error
    assert ORMap.get(initial, :absent) == nil
    assert ORMap.get(initial, 1) == nil

    removed = ORMap.remove(initial, 1)
    assert ORMap.fetch(removed, 1) == :error
    assert ORMap.fetch(removed, 1.0) == {:ok, false}
    restored = ORMap.join(removed, ORMap.put(ORMap.new(), 1, :b, nil))
    assert ORMap.fetch(restored, 1) == {:ok, nil}
  end

  test "clear records only observed dots across all keys without resetting histories" do
    empty = ORMap.new()
    before = empty |> ORMap.put(1, :a, :old) |> ORMap.put(nil, :a, false)
    latest = before |> ORMap.put(1, :a, :new) |> ORMap.put(1.0, :a, nil)
    cleared = ORMap.clear(latest)

    assert ORMap.clear(empty) == empty
    assert ORMap.clear(cleared) == cleared
    assert cleared.registers == latest.registers
    assert ORMap.value(cleared) == %{}
    assert ORMap.fetch(cleared, 1) == :error
    assert ORMap.fetch(cleared, 1.0) == :error
    assert ORMap.fetch(cleared, nil) == :error

    for stale <- [empty, before, latest, ORMap.remove(before, nil)] do
      assert ORMap.join(cleared, stale) == cleared
      assert ORMap.join(stale, cleared) == cleared
    end

    concurrent = before |> ORMap.put(1, :b, :unseen) |> ORMap.put(:new, :b, nil)
    restored = cleared |> ORMap.put(nil, :a, :fresh) |> ORMap.join(concurrent)
    assert ORMap.value(restored) == %{1 => :unseen, nil => :fresh, :new => nil}
    assert ORMap.join(restored, latest) == restored
    assert ORMap.join(restored, cleared) == restored
    assert ORMap.value(ORMap.clear(restored)) == %{}
  end

  # Independent event ledger: every put has a unique scenario event ID and
  # its key-local Lamport time. A remove records exactly the locally seen
  # put IDs for that key. The model never reads the implementation's fields.
  defp model_new, do: %{writes: %{}, removed: MapSet.new()}

  defp model_put(state, event, key, actor, value) do
    time =
      state.writes
      |> Map.values()
      |> Enum.filter(fn {k, _, _, _} -> k === key end)
      |> Enum.map(fn {_, time, _, _} -> time end)
      |> Enum.max(fn -> 0 end)

    %{state | writes: Map.put(state.writes, event, {key, time + 1, actor, value})}
  end

  defp model_remove(state, key) do
    observed =
      for {id, {k, _, _, _}} <- state.writes, k === key, into: MapSet.new(), do: id

    %{state | removed: MapSet.union(state.removed, observed)}
  end

  defp model_clear(state), do: %{state | removed: MapSet.new(Map.keys(state.writes))}

  defp model_join(a, b) do
    %{writes: Map.merge(a.writes, b.writes), removed: MapSet.union(a.removed, b.removed)}
  end

  defp model_value(state) do
    state.writes
    |> Enum.reject(fn {id, _} -> MapSet.member?(state.removed, id) end)
    |> Enum.group_by(fn {_, {key, _, _, _}} -> key end)
    |> Map.new(fn {key, events} ->
      {_, {_, _, _, value}} =
        Enum.max_by(events, fn {id, {_, time, actor, _}} -> {time, actor, id} end)

      {key, value}
    end)
  end

  test "500 three-writer histories with delayed snapshots match an independent event ledger" do
    for seed <- 1..500 do
      :rand.seed(:exsss, {seed + 1, seed * 31 + 1, seed * 7 + 3})
      initial = {ORMap.new(), model_new()}

      {replicas, _history} =
        Enum.reduce(1..60, {List.duplicate(initial, 3), [initial]}, fn event,
                                                                       {replicas, history} ->
          actor = :rand.uniform(3) - 1
          keys = [1, 1.0, nil, :key]
          key = Enum.random(keys)
          {local, model} = Enum.at(replicas, actor)

          {updated, expected} =
            case :rand.uniform(4) do
              1 ->
                value = if rem(event, 7) == 0, do: nil, else: {seed, event}
                {ORMap.put(local, key, actor, value), model_put(model, event, key, actor, value)}

              2 ->
                {ORMap.remove(local, key), model_remove(model, key)}

              3 ->
                {ORMap.clear(local), model_clear(model)}

              4 ->
                {stale, reference} = Enum.random(history)
                {ORMap.join(local, stale), model_join(model, reference)}
            end

          assert ORMap.value(updated) == model_value(expected), "seed #{seed}, event #{event}"

          for k <- keys ++ [:absent] do
            assert ORMap.get(updated, k) === Map.get(model_value(expected), k)
            assert ORMap.fetch(updated, k) === Map.fetch(model_value(expected), k)
          end

          {List.replace_at(replicas, actor, {updated, expected}), [{updated, expected} | history]}
        end)

      [{a, ma}, {b, mb}, {c, mc}] = replicas
      ab = ORMap.join(a, b)
      assert ab == ORMap.join(b, a)
      assert ORMap.join(a, a) == a
      merged = ORMap.join(ab, c)
      assert merged == ORMap.join(a, ORMap.join(b, c))
      assert ORMap.value(merged) == model_value(model_join(model_join(ma, mb), mc))
    end
  end
end
