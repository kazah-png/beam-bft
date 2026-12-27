defmodule BeamBft.CRDT.LWWFetchTest do
  use ExUnit.Case, async: true

  alias BeamBft.State.DeltaCRDT.{LWWMap, LWWRegister}

  test "an unwritten register and a winning nil are distinct" do
    empty = LWWRegister.new()
    assert LWWRegister.fetch(empty) == :error
    assert LWWRegister.value(empty) == nil

    a = LWWRegister.set_value(empty, :z, false)
    b = LWWRegister.set_value(a, :a, nil)
    assert LWWRegister.fetch(a) === {:ok, false}
    assert LWWRegister.fetch(b) === {:ok, nil}
    assert LWWRegister.value(b) == nil

    for stale <- [empty, a] do
      assert LWWRegister.fetch(LWWRegister.join(b, stale)) === {:ok, nil}
      assert LWWRegister.fetch(LWWRegister.join(stale, b)) === {:ok, nil}
    end

    c = LWWRegister.set_value(b, :a, :again)
    assert LWWRegister.fetch(c) === {:ok, :again}
  end

  test "concurrent ties use the existing deterministic winner even for nil and false" do
    a = LWWRegister.set_value(LWWRegister.new(), 1, nil)
    b = LWWRegister.set_value(LWWRegister.new(), 1.0, false)
    assert LWWRegister.fetch(LWWRegister.join(a, b)) === {:ok, nil}
    assert LWWRegister.fetch(LWWRegister.join(b, a)) === {:ok, nil}

    c = LWWRegister.set_value(b, 1.0, false)
    assert LWWRegister.fetch(LWWRegister.join(a, c)) === {:ok, false}
  end

  test "map fetch distinguishes nil and false with exact key identity" do
    m =
      LWWMap.new()
      |> LWWMap.set(1, :a, nil)
      |> LWWMap.set(1.0, :a, false)
      |> LWWMap.set(nil, :a, :nil_key)
      |> LWWMap.set(false, :a, :false_key)

    assert LWWMap.fetch(m, 1) === {:ok, nil}
    assert LWWMap.fetch(m, 1.0) === {:ok, false}
    assert LWWMap.fetch(m, nil) === {:ok, :nil_key}
    assert LWWMap.fetch(m, false) === {:ok, :false_key}
    assert LWWMap.fetch(m, :absent) === :error
    assert LWWMap.get(m, 1) === nil
    assert LWWMap.get(m, :absent) === nil

    for key <- [1, 1.0, nil, false, :absent] do
      assert LWWMap.fetch(m, key) === Map.fetch(LWWMap.value(m), key)
    end
  end

  test "map per-key resolution is stable across stale snapshots" do
    a = LWWMap.new() |> LWWMap.set(:x, :z, :before) |> LWWMap.set(:y, :z, nil)
    b = LWWMap.set(a, :x, :a, nil)
    c = LWWMap.new() |> LWWMap.set(:z, :b, false)
    merged = LWWMap.join(LWWMap.join(b, c), a)
    assert LWWMap.fetch(merged, :x) === {:ok, nil}
    assert LWWMap.fetch(merged, :y) === {:ok, nil}
    assert LWWMap.fetch(merged, :z) === {:ok, false}
    assert LWWMap.fetch(merged, :missing) === :error
    assert LWWMap.join(a, LWWMap.join(c, b)) === merged
    assert LWWMap.join(merged, merged) === merged
  end

  # Independent per-key model keeps only each winning observation. A write
  # advances the largest timestamp observed for that key. Writers are small
  # integers, whose order agrees with the existing deterministic tie-breaker.
  defp winner({time_a, actor_a, _} = a, {time_b, actor_b, _} = b) do
    if {time_a, actor_a} > {time_b, actor_b}, do: a, else: b
  end

  defp expected_value(model) do
    Map.new(model, fn {key, {_time, _actor, value}} -> {key, value} end)
  end

  defp assert_read_view(actual, model, keys) do
    expected = expected_value(model)
    assert LWWMap.value(actual) === expected

    for key <- keys do
      assert LWWMap.fetch(actual, key) === Map.fetch(expected, key)
      assert LWWMap.get(actual, key) === Map.get(expected, key)
    end
  end

  test "500 seeded map histories preserve payload presence and exact keys" do
    keys = [1, 1.0, nil, false, :x, :y]
    reads = [:absent | keys]

    for seed <- 1..500 do
      :rand.seed(:exsss, {seed, 19 * seed + 3, 5 * seed + 1})
      initial = {LWWMap.new(), %{}}

      {replicas, _history} =
        Enum.reduce(1..60, {List.duplicate(initial, 3), [initial]}, fn event,
                                                                       {replicas, history} ->
          actor = :rand.uniform(3) - 1
          {local, model} = Enum.at(replicas, actor)

          {updated, expected} =
            if :rand.uniform(2) == 1 do
              key = Enum.random(keys)
              value = Enum.random([nil, false, 1, 1.0, {seed, event}])

              time =
                case Map.fetch(model, key) do
                  {:ok, {clock, _, _}} -> clock + 1
                  :error -> 1
                end

              {LWWMap.set(local, key, actor, value), Map.put(model, key, {time, actor, value})}
            else
              {remote, other} = Enum.random(history)

              {LWWMap.join(local, remote),
               Map.merge(model, other, fn _key, a, b -> winner(a, b) end)}
            end

          assert_read_view(updated, expected, reads)
          {List.replace_at(replicas, actor, {updated, expected}), [{updated, expected} | history]}
        end)

      [{a, ma}, {b, mb}, {c, mc}] = replicas
      ab = LWWMap.join(a, b)
      assert ab === LWWMap.join(b, a)
      assert LWWMap.join(a, a) === a
      merged = LWWMap.join(ab, c)
      assert merged === LWWMap.join(a, LWWMap.join(b, c))
      model = Enum.reduce([ma, mb, mc], %{}, &Map.merge(&2, &1, fn _, x, y -> winner(x, y) end))
      assert_read_view(merged, model, reads)
    end
  end
end
