defmodule BeamBft.CRDT.AWORSetCausalTest do
  use ExUnit.Case, async: true

  alias BeamBft.State.DeltaCRDT.AWORSet

  test "removing an unseen element is an exact no-op" do
    initial = AWORSet.new()
    missing = Enum.reduce(1..1024, initial, &AWORSet.remove(&2, &1))
    assert missing === initial

    set = AWORSet.add(initial, :writer, 1)
    assert AWORSet.remove(set, 1.0) === set
    assert AWORSet.remove(set, :missing) === set
    removed = AWORSet.remove(set, 1)
    assert AWORSet.remove(removed, 1) === removed
    assert AWORSet.join(set, removed) === removed
  end

  test "clear preserves causal history and concurrent additions of the same and different elements" do
    empty = AWORSet.new()
    assert AWORSet.clear(empty) === empty

    a =
      empty
      |> AWORSet.add(:a, :shared)
      |> AWORSet.add(:a, :old)
      |> AWORSet.add(:a, :shared)
      |> AWORSet.remove(:old)

    b = AWORSet.add(a, :b, nil)
    cleared = AWORSet.clear(b)
    assert AWORSet.elements(cleared) === MapSet.new()
    assert cleared.ctx === b.ctx
    assert cleared.adds === b.adds
    assert cleared.removes === b.adds
    assert AWORSet.clear(cleared) === cleared

    for stale <- [empty, a, b] do
      assert AWORSet.join(cleared, stale) === cleared
      assert AWORSet.join(stale, cleared) === cleared
    end

    concurrent = a |> AWORSet.add(:c, :shared) |> AWORSet.add(:c, :new)
    merged = AWORSet.join(cleared, concurrent)
    assert AWORSet.elements(merged) === MapSet.new([:shared, :new])
    assert AWORSet.live(merged, :shared) === MapSet.new([{:c, 1}])

    revived = AWORSet.add(merged, :a, :old)
    assert AWORSet.live(revived, :old) === MapSet.new([{:a, 4}])
    assert AWORSet.join(cleared, revived) === revived
  end

  test "clear respects exact term identities and old empty tombstone entries" do
    set = AWORSet.new() |> AWORSet.add(1, 1) |> AWORSet.add(1.0, 1.0)
    # This empty mark is a state the previous remove/2 could produce.
    legacy = %{set | removes: %{unused: MapSet.new()}}
    removed = AWORSet.remove(legacy, 1)
    assert AWORSet.elements(removed) === MapSet.new([1.0])
    cleared = AWORSet.clear(removed)
    assert cleared.removes.unused === MapSet.new()
    assert cleared.removes[1] === MapSet.new([{1, 1}])
    assert cleared.removes[1.0] === MapSet.new([{1.0, 1}])
    assert map_size(cleared.removes) == 3
    assert AWORSet.clear(cleared) === cleared

    newer = AWORSet.add(set, 1.0, :unused)
    assert AWORSet.elements(AWORSet.join(cleared, newer)) === MapSet.new([:unused])
  end

  test "observed remove and clear converge in 500 single-writer histories" do
    actors = [1, 1.0, :third]
    elements = [1, 1.0, :left, :right, nil, {:pair, 7}]

    for seed <- 1..500 do
      :rand.seed(:exsss, {seed, 19 * seed + 3, 37 * seed + 9})
      initial = {AWORSet.new(), %{}, MapSet.new()}

      {states, snapshots} =
        Enum.reduce(1..60, {List.duplicate(initial, 3), [initial]}, fn _, {states, history} ->
          idx = :rand.uniform(3) - 1
          actor = Enum.at(actors, idx)
          {set, ledger, removed} = local = Enum.at(states, idx)
          element = Enum.random(elements)

          next =
            case :rand.uniform(5) do
              op when op in [1, 2] ->
                # Writers advance their own sequence only; the flat ledger
                # does not use the set's context or per-element dot maps.
                seq = 1 + Enum.count(ledger, fn {{id, _}, _} -> id === actor end)

                {AWORSet.add(set, actor, element), Map.put(ledger, {actor, seq}, element),
                 removed}

              3 ->
                observed =
                  for {dot, value} <- ledger, value === element, into: MapSet.new(), do: dot

                {AWORSet.remove(set, element), ledger, MapSet.union(removed, observed)}

              4 ->
                {AWORSet.clear(set), ledger, MapSet.new(Map.keys(ledger))}

              5 ->
                merge(local, Enum.random(history))
            end

          check(next, elements)
          assert merge(local, next) === next
          {List.replace_at(states, idx, next), [next | history]}
        end)

      [a, b, c] = states
      assert merge(a, a) === a
      assert merge(a, b) === merge(b, a)
      assert merge(merge(a, b), c) === merge(a, merge(b, c))

      combined = Enum.reduce(snapshots, initial, &merge/2)
      check(combined, elements)
      assert Enum.reduce(Enum.reverse(snapshots), initial, &merge/2) === combined
      assert Enum.reduce(states, initial, &merge/2) === combined
    end
  end

  defp merge({a, al, ar}, {b, bl, br}) do
    {AWORSet.join(a, b), Map.merge(al, bl), MapSet.union(ar, br)}
  end

  defp check({set, ledger, removed}, elements) do
    expected_adds =
      Enum.reduce(ledger, %{}, fn {dot, element}, acc ->
        Map.update(acc, element, MapSet.new([dot]), &MapSet.put(&1, dot))
      end)

    expected_removes =
      Enum.reduce(removed, %{}, fn dot, acc ->
        element = Map.fetch!(ledger, dot)
        Map.update(acc, element, MapSet.new([dot]), &MapSet.put(&1, dot))
      end)

    assert set.adds === expected_adds
    assert set.removes === expected_removes
    assert set.ctx.cloud === MapSet.new(Map.keys(ledger))

    assert set.ctx.vclock ===
             Enum.reduce(ledger, %{}, fn {{actor, seq}, _}, acc ->
               Map.update(acc, actor, seq, &max(&1, seq))
             end)

    live = Enum.reject(ledger, fn {dot, _} -> MapSet.member?(removed, dot) end)
    assert AWORSet.elements(set) === MapSet.new(live, &elem(&1, 1))

    for element <- elements do
      dots = for {dot, value} <- live, value === element, into: MapSet.new(), do: dot
      assert AWORSet.live(set, element) === dots
      assert AWORSet.member?(set, element) == MapSet.size(dots) > 0
    end
  end
end
