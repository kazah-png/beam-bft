defmodule BeamBft.CRDT.SemilatticeTest do
  @moduledoc """
  Property tests proving that `DeltaCRDT.join/2` is a true join-semilattice:
  commutative, associative and idempotent, across 500 randomized causal
  histories.
  """
  use ExUnit.Case, async: true

  alias BeamBft.State.DeltaCRDT

  @iterations 500

  defp random_set(seed) do
    :rand.seed(:exsss, {seed, seed * 7 + 1, seed * 13 + 2})

    Enum.reduce(1..60, DeltaCRDT.AWORSet.new(), fn _, st ->
      element = :rand.uniform(6)
      replica = :rand.uniform(3)

      if :rand.uniform(2) == 1,
        do: DeltaCRDT.AWORSet.add(st, replica, element),
        else: DeltaCRDT.AWORSet.remove(st, element)
    end)
  end

  defp random_counter(seed) do
    :rand.seed(:exsss, {seed + 1000, seed * 31 + 7, seed + 5})

    Enum.reduce(1..40, DeltaCRDT.PNCounter.new(), fn _, st ->
      replica = :rand.uniform(3)

      if :rand.uniform(2) == 1,
        do: DeltaCRDT.PNCounter.increment(st, replica),
        else: DeltaCRDT.PNCounter.decrement(st, replica)
    end)
  end

  test "AWORSet join is commutative, associative and idempotent" do
    for i <- 1..@iterations do
      a = random_set(i)
      b = random_set(i + 100_000)
      c = random_set(i + 200_000)

      assert DeltaCRDT.join(a, b) == DeltaCRDT.join(b, a), "commutativity failed at #{i}"

      assert DeltaCRDT.join(DeltaCRDT.join(a, b), c) == DeltaCRDT.join(a, DeltaCRDT.join(b, c)),
             "associativity failed at #{i}"

      assert DeltaCRDT.join(a, a) == a, "idempotency failed at #{i}"
    end
  end

  test "PNCounter join is commutative, associative and idempotent" do
    for i <- 1..@iterations do
      a = random_counter(i)
      b = random_counter(i + 100_000)
      c = random_counter(i + 200_000)

      assert DeltaCRDT.join(a, b) == DeltaCRDT.join(b, a), "commutativity failed at #{i}"

      assert DeltaCRDT.join(DeltaCRDT.join(a, b), c) == DeltaCRDT.join(a, DeltaCRDT.join(b, c)),
             "associativity failed at #{i}"

      assert DeltaCRDT.join(a, a) == a, "idempotency failed at #{i}"
    end
  end

  test "AWORSet resolves concurrent add/remove add-wins" do
    a = DeltaCRDT.AWORSet.add(DeltaCRDT.AWORSet.new(), :a, :x)
    removed = DeltaCRDT.AWORSet.remove(a, :x)
    # a concurrent add on an independent replica (dot unseen by the remove context)
    b = DeltaCRDT.AWORSet.add(DeltaCRDT.AWORSet.new(), :b, :x)
    merged = DeltaCRDT.join(removed, b)
    assert DeltaCRDT.AWORSet.member?(merged, :x)
  end

  test "AWORSet sequential remove wins over previously observed adds" do
    a = DeltaCRDT.AWORSet.add(DeltaCRDT.AWORSet.new(), :a, :x)
    b = DeltaCRDT.AWORSet.add(a, :b, :x)
    removed = DeltaCRDT.AWORSet.remove(b, :x)
    assert not DeltaCRDT.AWORSet.member?(removed, :x)
    assert DeltaCRDT.AWORSet.elements(removed) == MapSet.new()
  end

  test "PNCounter value is sum of positives minus negatives" do
    c0 = DeltaCRDT.PNCounter.new()
    c0 = c0 |> DeltaCRDT.PNCounter.increment(:a) |> DeltaCRDT.PNCounter.increment(:a)
    c0 = DeltaCRDT.PNCounter.increment(c0, :b)
    c0 = DeltaCRDT.PNCounter.decrement(c0, :b)
    assert DeltaCRDT.PNCounter.value(c0) == 2
  end
end
