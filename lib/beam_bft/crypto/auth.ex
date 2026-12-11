defmodule BeamBft.Crypto.Auth do
  @moduledoc """
  Ed25519 identities, signatures and Merkle hashing built directly on the
  Erlang/OTP `:crypto` NIF layer — no external crypto library.

  Every validator owns a long-lived Ed25519 keypair. All consensus messages
  (`Proposal`, `Prevote`, `Precommit`) are signed with the node's private key and
  verified against the node's public key before being admitted into quorum
  accounting. Block hashes are SHA-256 digests with domain-separation tags and a
  Merkle root over the transaction set.
  """

  @type public_key :: binary()
  @type secret_key :: binary()
  @type signature :: binary()
  @type hash :: binary()

  @ed25519 :ed25519

  @doc "Generates a fresh Ed25519 (public, secret) keypair."
  @spec keypair() :: %{public: public_key(), secret: secret_key()}
  def keypair do
    {public, secret} = :crypto.generate_key(:eddsa, @ed25519)
    %{public: public, secret: secret}
  end

  @doc "Signs `message` with `secret`, returning a raw 64-byte Ed25519 signature."
  @spec sign(binary(), secret_key()) :: signature()
  def sign(message, secret) do
    :crypto.sign(:eddsa, :none, message, [secret, @ed25519])
  end

  @doc "Verifies `signature` over `message` against `public`."
  @spec verify?(binary(), signature(), public_key()) :: boolean()
  def verify?(message, signature, public) do
    :crypto.verify(:eddsa, :none, message, signature, [public, @ed25519])
  end

  @doc "SHA-256 digest."
  @spec sha256(binary()) :: hash()
  def sha256(data), do: :crypto.hash(:sha256, data)

  @doc """
  Domain-separated digest. The tag prevents cross-protocol replay across message
  kinds while keeping the input fully deterministic.
  """
  @spec digest(binary(), binary()) :: hash()
  def digest(domain, data), do: sha256(<<"BEAM-BFT/", domain::binary, 0, data::binary>>)

  @doc """
  Merkle root over a list of binary leaves. Odd levels are resolved by promoting
  the last sibling so the tree stays balanced (a common Merkle convention).
  """
  @spec merkle_root([binary()]) :: hash()
  def merkle_root(leaves) when leaves == [], do: sha256(<<0>>)

  def merkle_root(leaves) do
    leaves |> Enum.map(&sha256/1) |> merkle_level()
  end

  defp merkle_level([single]), do: single

  defp merkle_level(level) do
    level =
      if rem(length(level), 2) == 1,
        do: level ++ [List.last(level)],
        else: level

    level
    |> Enum.chunk_every(2)
    |> Enum.map(fn [l, r] -> sha256(l <> r) end)
    |> merkle_level()
  end
end
