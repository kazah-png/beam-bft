defmodule BeamBft.CRDT.LWWCausalTest do
  use ExUnit.Case, async: true

  alias BeamBft.State.DeltaCRDT.{LWWRegister, LWWMap, ORMap}

  test "a write after observing another replica outranks that replica's older writes" do
    old =
      Enum.reduce(1..20, LWWRegister.new(), fn n, r ->
        LWWRegister.set_value(r, :z, n)
      end)

    next = LWWRegister.set_value(old, :a, :replacement)
    assert LWWRegister.value(next) == :replacement
    assert LWWRegister.value(LWWRegister.join(next, old)) == :replacement
    assert LWWRegister.value(LWWRegister.join(old, next)) == :replacement

    last = next |> LWWRegister.set_value(:z, :again) |> LWWRegister.set_value(:a, :final)
    assert LWWRegister.value(last) == :final
    assert LWWRegister.value(LWWRegister.join(last, next)) == :final
  end

  test "logical time precedes actor order, which only breaks concurrent ties" do
    a = LWWRegister.new() |> LWWRegister.set_value(:a, :early)
    a2 = LWWRegister.set_value(a, :a, :later)
    z = LWWRegister.new() |> LWWRegister.set_value(:z, :other)

    assert LWWRegister.value(LWWRegister.join(a, z)) == :other
    assert LWWRegister.value(LWWRegister.join(a2, z)) == :later
    assert LWWRegister.value(LWWRegister.join(z, a2)) == :later

    # Numerically equal but distinct replica identifiers need a strict tie-break.
    i = LWWRegister.set_value(LWWRegister.new(), 1, :integer)
    f = LWWRegister.set_value(LWWRegister.new(), 1.0, :float)

    assert LWWRegister.value(LWWRegister.join(i, f)) == :integer
    assert LWWRegister.value(LWWRegister.join(f, i)) == :integer
  end

  test "composed maps inherit per-key causal replacement" do
    a = LWWMap.new() |> LWWMap.set(:x, :z, :before) |> LWWMap.set(:y, :z, 10)
    b = LWWMap.set(a, :x, :a, :after)
    assert LWWMap.value(LWWMap.join(a, b)) == %{x: :after, y: 10}

    c = ORMap.new() |> ORMap.put(:x, :z, :before) |> ORMap.put(:y, :z, 10)
    d = c |> ORMap.remove(:x) |> ORMap.put(:x, :a, :after)
    assert ORMap.value(ORMap.join(c, d)) == %{x: :after, y: 10}
  end

  # Independent model retains just a winning logical timestamp and value.
  # Each of three writers mutates its own local state; deliveries can use
  # any saved snapshot, including after newer states have arrived.
  defp winner(nil, other), do: other
  defp winner(first, nil), do: first

  defp winner({time_a, actor_a, _} = a, {time_b, actor_b, _} = b) do
    if {time_a, actor_a} > {time_b, actor_b}, do: a, else: b
  end

  defp model_value(nil), do: nil
  defp model_value({_time, _actor, value}), do: value

  test "500 causal delivery histories agree with an independent register model" do
    for seed <- 1..500 do
      :rand.seed(:exsss, {seed, seed * 17 + 3, seed + 1})
      initial = {LWWRegister.new(), nil}

      {replicas, _history} =
        Enum.reduce(1..60, {List.duplicate(initial, 3), [initial]}, fn event,
                                                                       {replicas, history} ->
          actor = :rand.uniform(3) - 1
          {local, model} = Enum.at(replicas, actor)

          {updated, expected} =
            if :rand.uniform(2) == 1 do
              time = if model, do: elem(model, 0) + 1, else: 1
              value = {seed, event}
              {LWWRegister.set_value(local, actor, value), {time, actor, value}}
            else
              {remote, other} = Enum.random(history)
              {LWWRegister.join(local, remote), winner(model, other)}
            end

          assert LWWRegister.value(updated) == model_value(expected),
                 "seed #{seed}, event #{event}"

          {List.replace_at(replicas, actor, {updated, expected}), [{updated, expected} | history]}
        end)

      [{a, ma}, {b, mb}, {c, mc}] = replicas
      ab = LWWRegister.join(a, b)
      assert ab == LWWRegister.join(b, a)
      assert LWWRegister.join(a, a) == a
      merged = LWWRegister.join(ab, c)
      assert merged == LWWRegister.join(a, LWWRegister.join(b, c))
      assert LWWRegister.value(merged) == model_value(winner(winner(ma, mb), mc))
    end
  end
end
