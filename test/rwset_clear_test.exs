defmodule BeamBft.CRDT.RWSetClearTest do
  use ExUnit.Case, async: true

  alias BeamBft.State.DeltaCRDT
  alias BeamBft.State.DeltaCRDT.RWSet

  test "clear masks concurrent adds only at known keys, including absent keys" do
    empty = RWSet.new()
    assert RWSet.clear(empty, :r) === empty

    initial = empty |> RWSet.add(:a, :present) |> RWSet.remove(:a, :absent)
    cleared = RWSet.clear(initial, :r)

    assert RWSet.elements(cleared) === MapSet.new()
    assert cleared.entries.present.values === MapSet.new([{{:r, 1}, :remove}])
    assert cleared.entries.absent.values === MapSet.new([{{:r, 1}, :remove}])

    concurrent =
      initial |> RWSet.add(:b, :present) |> RWSet.add(:b, :absent) |> RWSet.add(:b, :unseen)

    merged = RWSet.join(cleared, concurrent)
    assert RWSet.elements(merged) === MapSet.new([:unseen])
    assert merged.entries.present.values === MapSet.new([{{:r, 1}, :remove}, {{:b, 1}, :add}])
    assert merged.entries.absent.values === MapSet.new([{{:r, 1}, :remove}, {{:b, 1}, :add}])
    assert merged.entries.unseen === concurrent.entries.unseen

    restored = merged |> RWSet.add(:a, :present) |> RWSet.add(:a, :absent)
    assert RWSet.elements(restored) === MapSet.new([:present, :absent, :unseen])

    for stale <- [empty, initial, cleared, concurrent, merged] do
      assert RWSet.join(restored, stale) === restored
    end
  end

  test "clear records a fresh per-key mark on every call with retained history" do
    start =
      RWSet.new()
      |> RWSet.add(:a, 1)
      |> RWSet.add(:a, 1.0)
      |> RWSet.remove(:a, nil)
      |> RWSet.add(:a, false)

    first = RWSet.clear(start, :a)
    second = RWSet.clear(first, :a)
    assert first !== second
    assert RWSet.elements(first) === MapSet.new()
    assert RWSet.elements(second) === MapSet.new()

    for key <- [1, 1.0, nil, false] do
      assert first.entries[key].values === MapSet.new([{{:a, 2}, :remove}])
      assert second.entries[key].values === MapSet.new([{{:a, 3}, :remove}])
      assert second.entries[key].ctx.cloud === MapSet.new([{:a, 1}, {:a, 2}, {:a, 3}])
      assert second.entries[key].ctx.vclock === %{a: 3}
    end

    assert RWSet.join(start, second) === second
    assert RWSet.join(first, second) === second
    # An add that observed only the first clear loses to the second.
    early = RWSet.add(first, :b, 1)
    refute RWSet.member?(RWSet.join(early, second), 1)
    late = RWSet.add(RWSet.join(early, second), :b, 1)
    assert RWSet.elements(late) === MapSet.new([1])
    assert late.entries[1.0] === second.entries[1.0]
  end

  test "concurrent clears commute, and a later add needs both remove marks" do
    initial = RWSet.add(RWSet.new(), :a, :key)
    b = RWSet.clear(initial, :b)
    c = RWSet.clear(initial, :c)
    both = DeltaCRDT.join(b, c)

    assert both === DeltaCRDT.apply_delta(c, b)
    assert both.entries.key.values === MapSet.new([{{:b, 1}, :remove}, {{:c, 1}, :remove}])
    assert RWSet.join(both, initial) === both

    partial = RWSet.add(b, :a, :key)
    refute RWSet.member?(DeltaCRDT.join(partial, c), :key)
    restored = RWSet.add(DeltaCRDT.join(partial, c), :a, :key)
    assert RWSet.member?(restored, :key)
    assert RWSet.join(restored, both) === restored
  end

  test "500 valid three-writer histories with whole-set clears match a flat causal ledger" do
    actors = [1, 1.0, :third]
    keys = [nil, false, 1, 1.0, :same, {:pair, 7}]

    for seed <- 1..500 do
      :rand.seed(:exsss, {seed + 7000, 29 * seed + 5, 43 * seed + 9})
      initial = {RWSet.new(), %{}, MapSet.new()}

      {states, snapshots} =
        Enum.reduce(1..60, {List.duplicate(initial, 3), [initial]}, fn _, {states, history} ->
          idx = :rand.uniform(3) - 1
          actor = Enum.at(actors, idx)
          {set, marks, discarded} = local = Enum.at(states, idx)
          key = Enum.random(keys)

          next =
            case :rand.uniform(6) do
              op when op in [1, 2, 3, 4] ->
                mark = if op <= 2, do: :add, else: :remove
                {marks, discarded} = update(marks, discarded, key, actor, mark)
                {apply(RWSet, mark, [set, actor, key]), marks, discarded}

              5 ->
                # The independent ledger derives known keys from all observed
                # events, not the implementation's entries or membership.
                known =
                  MapSet.new(Map.keys(marks), fn {k, _, _} -> k end)

                {marks, discarded} =
                  Enum.reduce(known, {marks, discarded}, fn k, {m, d} ->
                    update(m, d, k, actor, :remove)
                  end)

                {RWSet.clear(set, actor), marks, discarded}

              6 ->
                merge(local, Enum.random(history))
            end

          check(next, keys)
          assert merge(local, next) === next
          {List.replace_at(states, idx, next), [next | history]}
        end)

      [a, b, c] = states
      assert merge(a, a) === a
      assert merge(a, b) === merge(b, a)
      assert merge(merge(a, b), c) === merge(a, merge(b, c))
      combined = Enum.reduce(snapshots, initial, &merge/2)
      check(combined, keys)
      assert Enum.reduce(Enum.reverse(snapshots), initial, &merge/2) === combined
      assert Enum.reduce(states, initial, &merge/2) === combined
    end
  end

  defp update(marks, discarded, key, actor, mark) do
    observed = Enum.filter(Map.keys(marks), fn {k, _, _} -> k === key end)
    seq = 1 + Enum.count(observed, fn {_, id, _} -> id === actor end)
    {Map.put(marks, {key, actor, seq}, mark), MapSet.union(discarded, MapSet.new(observed))}
  end

  defp merge({a, am, ad}, {b, bm, bd}) do
    {RWSet.join(a, b), Map.merge(am, bm), MapSet.union(ad, bd)}
  end

  defp check({set, marks, discarded}, keys) do
    expected =
      for key <- keys, reduce: MapSet.new() do
        acc ->
          observed = Enum.filter(marks, fn {{k, _, _}, _} -> k === key end)
          live = Enum.reject(observed, fn {dot, _} -> MapSet.member?(discarded, dot) end)
          member = live != [] and Enum.all?(live, fn {_, m} -> m === :add end)
          assert RWSet.member?(set, key) === member

          if observed == [] do
            refute Map.has_key?(set.entries, key)
          else
            actual = Map.fetch!(set.entries, key)
            assert actual.values === MapSet.new(live, fn {{_, id, seq}, m} -> {{id, seq}, m} end)

            assert actual.ctx.cloud ===
                     MapSet.new(observed, fn {{_, id, seq}, _} -> {id, seq} end)

            assert actual.ctx.vclock ===
                     Enum.reduce(observed, %{}, fn {{_, id, seq}, _}, vv ->
                       Map.update(vv, id, seq, &max(&1, seq))
                     end)
          end

          if member, do: MapSet.put(acc, key), else: acc
      end

    assert RWSet.elements(set) === expected
  end
end
