defmodule BeamBft.CRDT.CounterAmountTest do
  use ExUnit.Case, async: true

  alias BeamBft.State.DeltaCRDT.{GCounter, PNCounter}

  test "unit calls remain equivalent and zero is an exact no-op" do
    g = GCounter.new()
    p = PNCounter.new()

    assert GCounter.increment(g, :a) === GCounter.increment(g, :a, 1)
    assert PNCounter.increment(p, :a) === PNCounter.increment(p, :a, 1)
    assert PNCounter.decrement(p, :a) === PNCounter.decrement(p, :a, 1)

    g = GCounter.increment(g, :a, 12)
    p = p |> PNCounter.increment(:a, 12) |> PNCounter.decrement(:a, 7)

    assert GCounter.increment(g, :never_seen, 0) === g
    assert PNCounter.increment(p, :never_seen, 0) === p
    assert PNCounter.decrement(p, :never_seen, 0) === p
    assert GCounter.value(g) == 12
    assert PNCounter.value(p) == 5
    assert p.ctx.vclock === %{a: 2}
    assert p.ctx.cloud === MapSet.new([{:a, 1}, {:a, 2}])
  end

  test "large quantities are exact and use one causal event per nonzero call" do
    n = Integer.pow(2, 128)
    ga = GCounter.increment(GCounter.new(), 1, n)
    gb = GCounter.increment(GCounter.new(), 1.0, n + 3)
    g = GCounter.join(ga, gb)
    assert GCounter.value(g) == 2 * n + 3
    assert map_size(g.counters) == 2

    pa = PNCounter.increment(PNCounter.new(), 1, n)
    pb = PNCounter.decrement(PNCounter.new(), 1.0, n + 3)
    p = PNCounter.join(pa, pb)
    assert PNCounter.value(p) == -3
    assert p.ctx.cloud === MapSet.new([{1, 1}, {1.0, 1}])

    p = PNCounter.increment(p, 1, 8)
    assert PNCounter.value(p) == 5
    assert PNCounter.join(p, pa) === p
    assert PNCounter.join(pb, p) === p
    assert p.ctx.vclock === %{1 => 2, 1.0 => 1}
  end

  test "negative, fractional and non-integer amounts are rejected" do
    for invalid <- [-1, -999, 1.0, 0.0, 1.5, true, nil, "3", :three] do
      assert_raise FunctionClauseError, fn -> GCounter.increment(GCounter.new(), :a, invalid) end

      assert_raise FunctionClauseError, fn ->
        PNCounter.increment(PNCounter.new(), :a, invalid)
      end

      assert_raise FunctionClauseError, fn ->
        PNCounter.decrement(PNCounter.new(), :a, invalid)
      end
    end
  end

  test "weighted counters converge against an event ledger under 500 single-writer histories" do
    actors = [1, 1.0, :third]

    for seed <- 1..500 do
      :rand.seed(:exsss, {seed, 13 * seed + 1, 31 * seed + 7})
      initial = {GCounter.new(), PNCounter.new(), MapSet.new()}

      {states, snapshots} =
        Enum.reduce(1..60, {List.duplicate(initial, 3), [initial]}, fn event, {states, history} ->
          idx = :rand.uniform(3) - 1
          actor = Enum.at(actors, idx)
          {g, p, ledger} = Enum.at(states, idx)

          next =
            case :rand.uniform(3) do
              1 ->
                amount = :rand.uniform(10_000) - 1

                update =
                  if amount == 0, do: ledger, else: MapSet.put(ledger, {event, actor, amount})

                {GCounter.increment(g, actor, amount), PNCounter.increment(p, actor, amount),
                 update}

              2 ->
                amount = :rand.uniform(10_000) - 1

                update =
                  if amount == 0, do: ledger, else: MapSet.put(ledger, {event, actor, -amount})

                {g, PNCounter.decrement(p, actor, amount), update}

              3 ->
                merge({g, p, ledger}, Enum.random(history))
            end

          check(next)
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

  defp merge({ag, ap, al}, {bg, bp, bl}) do
    {GCounter.join(ag, bg), PNCounter.join(ap, bp), MapSet.union(al, bl)}
  end

  defp check({g, p, ledger}) do
    {positive, negative, counts} =
      Enum.reduce(ledger, {%{}, %{}, %{}}, fn {_event, actor, signed}, {pos, neg, counts} ->
        counts = Map.update(counts, actor, 1, &(&1 + 1))

        if signed > 0 do
          {Map.update(pos, actor, signed, &(&1 + signed)), neg, counts}
        else
          {pos, Map.update(neg, actor, -signed, &(&1 - signed)), counts}
        end
      end)

    assert g.counters === positive
    assert p.p === positive
    assert p.n === negative
    assert p.ctx.vclock === counts

    assert p.ctx.cloud ===
             MapSet.new(for {actor, count} <- counts, seq <- 1..count, do: {actor, seq})

    assert GCounter.value(g) == Enum.sum(Map.values(positive))
    assert PNCounter.value(p) == Enum.sum(Map.values(positive)) - Enum.sum(Map.values(negative))
  end
end
