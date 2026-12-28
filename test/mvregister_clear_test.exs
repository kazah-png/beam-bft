defmodule BeamBft.CRDT.MVRegisterClearTest do
  use ExUnit.Case, async: true

  alias BeamBft.State.DeltaCRDT.MVRegister

  test "clear removes observed values without forgetting dots or allocating a new one" do
    empty = MVRegister.new()
    assert MVRegister.clear(empty) === empty

    a = MVRegister.write(empty, :a, :old)
    b = MVRegister.write(empty, :b, :other)
    observed = MVRegister.join(a, b)
    cleared = MVRegister.clear(observed)

    assert MVRegister.value(cleared) === MapSet.new()
    assert cleared.ctx === observed.ctx
    assert cleared.values === MapSet.new()
    assert MVRegister.clear(cleared) === cleared

    for stale <- [empty, a, b, observed] do
      assert MVRegister.join(stale, cleared) === cleared
      assert MVRegister.join(cleared, stale) === cleared
    end
  end

  test "concurrent unseen writes survive clears, even with identical payloads" do
    initial = MVRegister.new()
    a = MVRegister.write(initial, :a, :shared)
    b = MVRegister.write(initial, :b, :shared)
    c = MVRegister.write(a, :a, :unseen)
    cleared = MVRegister.clear(a)

    merged = MVRegister.join(cleared, MVRegister.join(b, c))
    assert merged.values === MapSet.new([{{:b, 1}, :shared}, {{:a, 2}, :unseen}])
    assert MVRegister.value(merged) === MapSet.new([:shared, :unseen])
    assert MVRegister.join(merged, a) === merged
    assert MVRegister.join(MVRegister.clear(merged), merged) === MVRegister.clear(merged)
  end

  test "clearing a clear and then writing does not recycle the previous dot" do
    a = MVRegister.write(MVRegister.new(), :a, nil)
    cleared = MVRegister.clear(a)
    again = MVRegister.clear(cleared)
    revived = MVRegister.write(again, :a, nil)

    assert revived.values === MapSet.new([{{:a, 2}, nil}])
    assert revived.ctx.cloud === MapSet.new([{:a, 1}, {:a, 2}])
    assert MVRegister.value(revived) === MapSet.new([nil])
    assert MVRegister.join(revived, cleared) === revived
    assert MVRegister.join(a, revived) === revived
  end

  test "distinct numeric actors and payloads remain independent through clears" do
    a = MVRegister.write(MVRegister.new(), 1, 1)
    b = MVRegister.write(MVRegister.new(), 1.0, 1.0)
    joined = MVRegister.join(MVRegister.clear(a), b)

    assert joined.values === MapSet.new([{{1.0, 1}, 1.0}])
    assert MVRegister.value(joined) === MapSet.new([1.0])

    next = MVRegister.write(joined, 1, false)
    assert next.values === MapSet.new([{{1, 2}, false}])
    assert MVRegister.join(next, a) === next
    assert MVRegister.join(next, b) === next
    assert MVRegister.value(MVRegister.clear(next)) === MapSet.new()
  end

  test "observed clears and writes converge in 500 single-writer histories" do
    actors = [1, 1.0, :third]
    values = [nil, false, 1, 1.0, :same, {:pair, 7}]

    for seed <- 1..500 do
      :rand.seed(:exsss, {seed, 23 * seed + 5, 41 * seed + 11})
      initial = {MVRegister.new(), %{}, MapSet.new()}

      {states, snapshots} =
        Enum.reduce(1..60, {List.duplicate(initial, 3), [initial]}, fn _, {states, history} ->
          idx = :rand.uniform(3) - 1
          actor = Enum.at(actors, idx)
          {register, writes, discarded} = local = Enum.at(states, idx)

          next =
            case :rand.uniform(5) do
              op when op in [1, 2] ->
                value = Enum.random(values)
                seq = 1 + Enum.count(writes, fn {{id, _}, _} -> id === actor end)

                {MVRegister.write(register, actor, value), Map.put(writes, {actor, seq}, value),
                 MapSet.new(Map.keys(writes))}

              3 ->
                {MVRegister.clear(register), writes, MapSet.new(Map.keys(writes))}

              _ ->
                merge(local, Enum.random(history))
            end

          # The flat model records all write events and explicit observed
          # discards independently of the register's live set and context.
          check(next)
          assert merge(local, next) === next
          assert MapSet.subset?(discarded, elem(next, 2))
          {List.replace_at(states, idx, next), [next | history]}
        end)

      [a, b, c] = states
      assert merge(a, a) === a
      assert merge(a, b) === merge(b, a)
      assert merge(merge(a, b), c) === merge(a, merge(b, c))

      combined = Enum.reduce(snapshots, initial, &merge/2)
      check(combined)
      assert Enum.reduce(Enum.reverse(snapshots), initial, &merge/2) === combined
      assert Enum.reduce(states, initial, &merge/2) === combined
    end
  end

  defp merge({a, aw, ad}, {b, bw, bd}) do
    {MVRegister.join(a, b), Map.merge(aw, bw), MapSet.union(ad, bd)}
  end

  defp check({register, writes, discarded}) do
    expected = MapSet.new(Enum.reject(writes, fn {dot, _} -> MapSet.member?(discarded, dot) end))

    assert register.values === expected
    assert MVRegister.value(register) === MapSet.new(expected, &elem(&1, 1))
    assert register.ctx.cloud === MapSet.new(Map.keys(writes))

    assert register.ctx.vclock ===
             Enum.reduce(writes, %{}, fn {{actor, seq}, _}, acc ->
               Map.update(acc, actor, seq, &max(&1, seq))
             end)
  end
end
