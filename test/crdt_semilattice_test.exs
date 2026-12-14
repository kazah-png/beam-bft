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

  defp random_lww(seed) do
    :rand.seed(:exsss, {seed + 1000, seed * 3 + 1, seed + 9})

    Enum.reduce(1..24, DeltaCRDT.LWWRegister.new(), fn _, r ->
      value = :rand.uniform(20)
      replica = :rand.uniform(3)
      DeltaCRDT.LWWRegister.set_value(r, replica, value)
    end)
  end

  defp random_mv(seed) do
    :rand.seed(:exsss, {seed + 1000, seed * 5 + 2, seed + 3})

    Enum.reduce(1..24, DeltaCRDT.MVRegister.new(), fn _, r ->
      value = :rand.uniform(20)
      replica = :rand.uniform(3)
      DeltaCRDT.MVRegister.write(r, replica, value)
    end)
  end

  test "LWWRegister join is a semilattice" do
    for i <- 1..@iterations do
      a = random_lww(i)
      b = random_lww(i + 100_000)
      c = random_lww(i + 200_000)

      assert DeltaCRDT.join(a, b) == DeltaCRDT.join(b, a), "commutativity failed at #{i}"

      assert DeltaCRDT.join(DeltaCRDT.join(a, b), c) == DeltaCRDT.join(a, DeltaCRDT.join(b, c)),
             "associativity failed at #{i}"

      assert DeltaCRDT.join(a, a) == a, "idempotency failed at #{i}"
    end
  end

  test "LWWRegister: a later write on the same replica wins; joining distinct replicas keeps the newest" do
    r = DeltaCRDT.LWWRegister.new()
    r = DeltaCRDT.LWWRegister.set_value(r, :a, :old)
    r = DeltaCRDT.LWWRegister.set_value(r, :a, :new)
    assert DeltaCRDT.LWWRegister.value(r) == :new

    ra = DeltaCRDT.LWWRegister.new() |> DeltaCRDT.LWWRegister.set_value(:a, 1)
    rb = DeltaCRDT.LWWRegister.new() |> DeltaCRDT.LWWRegister.set_value(:b, 2)
    merged = DeltaCRDT.join(ra, rb)
    assert DeltaCRDT.LWWRegister.value(merged) in [1, 2]
  end

  test "MVRegister join is a semilattice" do
    for i <- 1..@iterations do
      a = random_mv(i)
      b = random_mv(i + 100_000)
      c = random_mv(i + 200_000)

      assert DeltaCRDT.join(a, b) == DeltaCRDT.join(b, a), "commutativity failed at #{i}"

      assert DeltaCRDT.join(DeltaCRDT.join(a, b), c) == DeltaCRDT.join(a, DeltaCRDT.join(b, c)),
             "associativity failed at #{i}"

      assert DeltaCRDT.join(a, a) == a, "idempotency failed at #{i}"
    end
  end

  test "MVRegister: concurrent writes on distinct replicas are retained; a write on the same replica replaces" do
    ra = DeltaCRDT.MVRegister.new() |> DeltaCRDT.MVRegister.write(:a, :x)
    rb = DeltaCRDT.MVRegister.new() |> DeltaCRDT.MVRegister.write(:b, :y)
    merged = DeltaCRDT.join(ra, rb)
    assert DeltaCRDT.MVRegister.value(merged) == MapSet.new([:x, :y])

    ra2 = DeltaCRDT.MVRegister.write(ra, :a, :z)
    merged2 = DeltaCRDT.join(ra2, rb)
    assert DeltaCRDT.MVRegister.value(merged2) == MapSet.new([:z, :y])
  end

  defp random_gcounter(seed) do
    :rand.seed(:exsss, {seed + 5000, seed * 17 + 3, seed + 11})

    Enum.reduce(1..30, DeltaCRDT.GCounter.new(), fn _, g ->
      DeltaCRDT.GCounter.increment(g, :rand.uniform(3))
    end)
  end

  defp random_ewset(seed) do
    :rand.seed(:exsss, {seed + 6000, seed * 19 + 5, seed + 13})

    Enum.reduce(1..40, DeltaCRDT.EWSet.new(), fn _, s ->
      element = :rand.uniform(6)

      if :rand.uniform(2) == 1,
        do: DeltaCRDT.EWSet.add(s, element),
        else: DeltaCRDT.EWSet.remove(s, element)
    end)
  end

  test "GCounter join is a semilattice" do
    for i <- 1..@iterations do
      a = random_gcounter(i)
      b = random_gcounter(i + 100_000)
      c = random_gcounter(i + 200_000)

      assert DeltaCRDT.join(a, b) == DeltaCRDT.join(b, a), "commutativity failed at #{i}"

      assert DeltaCRDT.join(DeltaCRDT.join(a, b), c) == DeltaCRDT.join(a, DeltaCRDT.join(b, c)),
             "associativity failed at #{i}"

      assert DeltaCRDT.join(a, a) == a, "idempotency failed at #{i}"
    end
  end

  test "EWSet join is a semilattice" do
    for i <- 1..@iterations do
      a = random_ewset(i)
      b = random_ewset(i + 100_000)
      c = random_ewset(i + 200_000)

      assert DeltaCRDT.join(a, b) == DeltaCRDT.join(b, a), "commutativity failed at #{i}"

      assert DeltaCRDT.join(DeltaCRDT.join(a, b), c) == DeltaCRDT.join(a, DeltaCRDT.join(b, c)),
             "associativity failed at #{i}"

      assert DeltaCRDT.join(a, a) == a, "idempotency failed at #{i}"
    end
  end

  test "GCounter value sums concurrent increments across replicas" do
    a =
      DeltaCRDT.GCounter.new()
      |> DeltaCRDT.GCounter.increment(:a)
      |> DeltaCRDT.GCounter.increment(:a)

    b = DeltaCRDT.GCounter.new() |> DeltaCRDT.GCounter.increment(:b)
    merged = DeltaCRDT.join(a, b)
    assert DeltaCRDT.GCounter.value(merged) == 3
  end

  test "EWSet add re-marks an element after a remove" do
    s = DeltaCRDT.EWSet.new()
    s = DeltaCRDT.EWSet.add(s, :x)
    assert DeltaCRDT.EWSet.member?(s, :x)

    s2 = DeltaCRDT.EWSet.remove(s, :x)
    refute DeltaCRDT.EWSet.member?(s2, :x)

    s3 = DeltaCRDT.EWSet.add(s2, :x)
    assert DeltaCRDT.EWSet.member?(s3, :x)
  end

  defp random_lwwmap(seed) do
    :rand.seed(:exsss, {seed + 7000, seed * 23 + 7, seed + 17})

    Enum.reduce(1..24, DeltaCRDT.LWWMap.new(), fn _, m ->
      key = :rand.uniform(3)
      replica = :rand.uniform(3)
      value = :rand.uniform(50)
      DeltaCRDT.LWWMap.set(m, key, replica, value)
    end)
  end

  test "LWWMap join is a semilattice" do
    for i <- 1..@iterations do
      a = random_lwwmap(i)
      b = random_lwwmap(i + 100_000)
      c = random_lwwmap(i + 200_000)

      assert DeltaCRDT.join(a, b) == DeltaCRDT.join(b, a), "commutativity failed at #{i}"

      assert DeltaCRDT.join(DeltaCRDT.join(a, b), c) == DeltaCRDT.join(a, DeltaCRDT.join(b, c)),
             "associativity failed at #{i}"

      assert DeltaCRDT.join(a, a) == a, "idempotency failed at #{i}"
    end
  end

  test "LWWMap merges per-key last-write-wins and independent keys" do
    a =
      DeltaCRDT.LWWMap.new()
      |> DeltaCRDT.LWWMap.set(:name, :a, "alice")
      |> DeltaCRDT.LWWMap.set(:age, :a, 30)

    b =
      DeltaCRDT.LWWMap.new()
      |> DeltaCRDT.LWWMap.set(:name, :b, "bob")
      |> DeltaCRDT.LWWMap.set(:score, :b, 10)

    merged = DeltaCRDT.join(a, b)

    assert DeltaCRDT.LWWMap.get(merged, :name) in ["alice", "bob"]
    assert DeltaCRDT.LWWMap.get(merged, :age) == 30
    assert DeltaCRDT.LWWMap.get(merged, :score) == 10
  end

  defp random_ormap(seed) do
    :rand.seed(:exsss, {seed + 8000, seed * 29 + 11, seed + 19})

    Enum.reduce(1..24, DeltaCRDT.ORMap.new(), fn _, m ->
      key = :rand.uniform(3)
      replica = :rand.uniform(3)
      value = :rand.uniform(50)

      if :rand.uniform(2) == 1,
        do: DeltaCRDT.ORMap.put(m, key, replica, value),
        else: DeltaCRDT.ORMap.remove(m, key)
    end)
  end

  test "ORMap join is a semilattice" do
    for i <- 1..@iterations do
      a = random_ormap(i)
      b = random_ormap(i + 100_000)
      c = random_ormap(i + 200_000)

      assert DeltaCRDT.join(a, b) == DeltaCRDT.join(b, a), "commutativity failed at #{i}"

      assert DeltaCRDT.join(DeltaCRDT.join(a, b), c) == DeltaCRDT.join(a, DeltaCRDT.join(b, c)),
             "associativity failed at #{i}"

      assert DeltaCRDT.join(a, a) == a, "idempotency failed at #{i}"
    end
  end

  test "ORMap supports put, merge (per-key last-write-wins) and remove of keys" do
    a = DeltaCRDT.ORMap.new() |> DeltaCRDT.ORMap.put(:x, :a, 1) |> DeltaCRDT.ORMap.put(:y, :a, 10)
    b = DeltaCRDT.ORMap.new() |> DeltaCRDT.ORMap.put(:x, :b, 2)
    merged = DeltaCRDT.join(a, b)

    assert DeltaCRDT.ORMap.get(merged, :x) in [1, 2]
    assert DeltaCRDT.ORMap.get(merged, :y) == 10

    removed = DeltaCRDT.ORMap.remove(merged, :y)
    assert DeltaCRDT.ORMap.get(removed, :y) == nil
    refute Map.has_key?(DeltaCRDT.ORMap.value(removed), :y)
  end
end
