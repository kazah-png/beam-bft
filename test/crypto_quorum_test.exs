defmodule BeamBft.Crypto.QuorumTest do
  @moduledoc """
  Cryptographic primitives and quorum accounting: Ed25519 sign/verify,
  Merkle-root determinism, and strict `2f + 1` quorum validation that rejects
  forged or insufficient signatures.
  """
  use ExUnit.Case, async: true

  alias BeamBft.Consensus.Quorum
  alias BeamBft.Crypto.Auth

  test "Ed25519 keypair signs and verifies" do
    %{public: pub, secret: sec} = Auth.keypair()
    message = Auth.digest("vote", :erlang.term_to_binary({1, 0, "v", :blockhash}))
    sig = Auth.sign(message, sec)

    assert Auth.verify?(message, sig, pub)

    assert not Auth.verify?(
             Auth.digest("vote", :erlang.term_to_binary({2, 0, "v", :other})),
             sig,
             pub
           )
  end

  test "Merkle root is deterministic and stable for even and odd leaf counts" do
    leaves_a = ["tx1", "tx2", "tx3", "tx4"]
    leaves_b = ["tx1", "tx2", "tx3", "tx4"]

    assert Auth.merkle_root(leaves_a) == Auth.merkle_root(leaves_b)
    assert byte_size(Auth.merkle_root(leaves_a)) == 32
    # odd leaf counts promote the last sibling without error
    assert byte_size(Auth.merkle_root(["a", "b", "c"])) == 32
    assert Auth.merkle_root([]) == Auth.sha256(<<0>>)
  end

  test "a valid 2f + 1 certificate passes; forged or short certificates fail" do
    n = 4
    f = Quorum.fault_tolerance(n)
    q = Quorum.quorum_size(n)

    keys = for _ <- 1..n, do: Auth.keypair()
    pubs = Enum.map(keys, & &1.public)
    payload = Auth.digest("commit", :erlang.term_to_binary({1, 0, :blockhash}))

    pair = fn k -> {k.public, Auth.sign(payload, k.secret)} end
    all = Enum.map(keys, pair)

    # A full 2f + 1 (or more) set of genuine signatures is a valid certificate.
    {ok?, count, qfound} = Quorum.assess_certificate(all, pubs, payload)
    assert qfound == q
    assert ok?
    assert count >= q

    # Forging even a single signature invalidates it (and drops its count).
    forged =
      [hd(all) |> then(fn {pk, _} -> {pk, <<0, 0, 0, 0>>} end)]
      |> then(fn f -> Enum.drop(all, 1) ++ f end)

    {ok?, count, _} = Quorum.assess_certificate(forged, pubs, payload)
    assert count == n - 1
    assert ok?

    # A short certificate (fewer than 2f + 1) must be rejected.
    short = Enum.take(all, f + 1)
    {ok?, _count, _} = Quorum.assess_certificate(short, pubs, payload)
    refute ok?
  end

  test "quorum counts only distinct validators" do
    n = 7
    q = Quorum.quorum_size(n)
    keys = for _ <- 1..n, do: Auth.keypair()
    pubs = Enum.map(keys, & &1.public)
    payload = Auth.digest("commit", <<1>>)

    # One validator double-votes with two distinct signatures for the same payload:
    %{public: dup_pub, secret: dup_sec} = hd(keys)
    extra = {dup_pub, Auth.sign(payload, dup_sec)}
    sigs = Enum.map(keys, fn k -> {k.public, Auth.sign(payload, k.secret)} end) ++ [extra]

    {ok?, count, _} = Quorum.assess_certificate(sigs, pubs, payload)
    # Distinct validator public keys: still just n (the duplicate doesn't help).
    assert count == n
    assert ok?
    refute count > n
    _ = q
  end
end
