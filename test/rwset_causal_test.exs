defmodule BeamBft.CRDT.RWSetCausalTest do
  use ExUnit.Case, async: true

  alias BeamBft.State.DeltaCRDT
  alias BeamBft.State.DeltaCRDT.RWSet

  test "an unseen remove wins over a concurrent add, but not a later observed add" do
    empty = RWSet.new()
    refute RWSet.member?(empty, :x)
    removed = RWSet.remove(empty, :r, :x)
    added = RWSet.add(empty, :a, :x)
    refute removed === empty
    refute RWSet.member?(removed, :x)
    assert RWSet.member?(added, :x)
    merged = RWSet.join(added, removed)
    refute RWSet.member?(merged, :x)
    assert RWSet.elements(merged) === MapSet.new()

    restored = RWSet.add(merged, :a, :x)
    assert RWSet.member?(restored, :x)
    assert restored.entries.x.values === MapSet.new([{{:a, 2}, :add}])

    for stale <- [empty, removed, added, merged] do
      assert RWSet.join(restored, stale) === restored
    end
  end

  test "an add must observe every concurrent remove before it can restore membership" do
    initial = RWSet.add(RWSet.new(), :a, :x)
    left = RWSet.remove(initial, :b, :x)
    right = RWSet.remove(initial, :c, :x)
    after_left = RWSet.add(left, :a, :x)
    assert RWSet.member?(after_left, :x)
    partial = RWSet.join(after_left, right)
    refute RWSet.member?(partial, :x)
    assert partial.entries.x.values === MapSet.new([{{:a, 2}, :add}, {{:c, 1}, :remove}])

    after_both = RWSet.add(partial, :a, :x)
    assert RWSet.member?(after_both, :x)
    assert RWSet.join(after_both, right) === after_both
    again = RWSet.remove(after_both, :b, :x)
    refute RWSet.member?(again, :x)
    assert RWSet.join(again, after_both) === again
  end

  test "different elements and exact numeric identities have independent dot sequences" do
    a = RWSet.add(RWSet.new(), 1, 1) |> RWSet.add(1, 1.0) |> RWSet.add(1, nil)
    b = RWSet.remove(RWSet.new(), 1.0, 1.0) |> RWSet.add(1.0, false)
    joined = RWSet.join(a, b)
    assert RWSet.elements(joined) === MapSet.new([1, nil, false])
    assert joined.entries[1].ctx.cloud === MapSet.new([{1, 1}])
    assert joined.entries[1.0].ctx.cloud === MapSet.new([{1, 1}, {1.0, 1}])
    restored = RWSet.add(joined, 1, 1.0)
    assert RWSet.elements(restored) === MapSet.new([1, 1.0, nil, false])
    assert restored.entries[1.0].values === MapSet.new([{{1, 2}, :add}])
    assert restored.entries[1] === joined.entries[1]
    refute RWSet.member?(restored, :missing)
  end

  test "generic join and delta application preserve the same state and query" do
    empty = RWSet.new()
    a = RWSet.add(empty, :a, :x)
    b = RWSet.add(empty, :b, :x)
    c = RWSet.remove(empty, :c, :x)
    joined = RWSet.join(a, b)
    assert RWSet.member?(joined, :x)
    assert joined.entries.x.values === MapSet.new([{{:a, 1}, :add}, {{:b, 1}, :add}])
    assert DeltaCRDT.join(a, b) === joined
    assert DeltaCRDT.apply_delta(a, b) === joined
    assert DeltaCRDT.join(joined, c) === RWSet.join(a, RWSet.join(b, c))
    refute RWSet.member?(DeltaCRDT.apply_delta(joined, c), :x)
  end

  test "500 valid three-writer histories agree with a flat mark/discard ledger" do
    actors = [1, 1.0, :third]
    keys = [nil, false, 1, 1.0, :same, {:pair, 7}]

    for seed <- 1..500 do
      :rand.seed(:exsss, {seed, 19 * seed + 7, 37 * seed + 13})
      initial = {RWSet.new(), %{}, MapSet.new()}

      {states, snapshots} =
        Enum.reduce(1..60, {List.duplicate(initial, 3), [initial]}, fn _, {states, history} ->
          idx = :rand.uniform(3) - 1
          actor = Enum.at(actors, idx)
          {set, marks, discarded} = local = Enum.at(states, idx)
          key = Enum.random(keys)

          next =
            case :rand.uniform(5) do
              op when op in [1, 2, 3, 4] ->
                mark = if op <= 2, do: :add, else: :remove
                observed = Enum.filter(Map.keys(marks), fn {k, _, _} -> k === key end)
                seq = 1 + Enum.count(observed, fn {_, id, _} -> id === actor end)
                state = apply(RWSet, mark, [set, actor, key])

                {state, Map.put(marks, {key, actor, seq}, mark),
                 MapSet.union(discarded, MapSet.new(observed))}

              _ ->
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
