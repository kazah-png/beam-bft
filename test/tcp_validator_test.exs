defmodule BeamBft.Consensus.TCPValidatorTest do
  @moduledoc """
  Wires the BFT protocol onto the real TCP transport: a signed consensus message
  (precommit) from validator A is serialised, shipped over TCP and applied to
  validator B's state machine — and vice versa.
  """
  use ExUnit.Case, async: true

  alias BeamBft.Consensus.{Block, TCPValidator, Validator}
  alias BeamBft.Crypto.Auth

  defp kill(pid), do: if(Process.alive?(pid), do: TCPValidator.stop(pid))

  defp signed_precommit(secret, voter, block_hash) do
    %Block.Precommit{
      height: 1,
      round: 0,
      voter: voter,
      block_hash: block_hash,
      signature: Auth.sign(Block.vote_signed(1, 0, voter, block_hash), secret)
    }
  end

  test "a signed Precommit from A is applied to B's state machine over real TCP" do
    keys = [Auth.keypair(), Auth.keypair()]

    validators = %{
      0 => %{pubkey: Enum.at(keys, 0).public},
      1 => %{pubkey: Enum.at(keys, 1).public}
    }

    {:ok, a} =
      TCPValidator.start_link(Validator.new_node(0, 2, validators, Enum.at(keys, 0).secret, %{}))

    {:ok, b} =
      TCPValidator.start_link(Validator.new_node(1, 2, validators, Enum.at(keys, 1).secret, %{}))

    on_exit(fn ->
      kill(a)
      kill(b)
    end)

    :ok = TCPValidator.connect(a, 1, {127, 0, 0, 1}, TCPValidator.port(b))
    :ok = TCPValidator.connect(b, 0, {127, 0, 0, 1}, TCPValidator.port(a))

    bh = <<1>>
    :ok = TCPValidator.send(a, 1, {:precommit, signed_precommit(Enum.at(keys, 0).secret, 0, bh)})
    :ok = TCPValidator.drain(b)

    state_b = TCPValidator.state(b)
    assert MapSet.member?(Map.get(state_b.precommits, bh, MapSet.new()), 0)

    # Bidirectional: B now precommits a different block back to A.
    bh2 = <<2>>
    :ok = TCPValidator.send(b, 0, {:precommit, signed_precommit(Enum.at(keys, 1).secret, 1, bh2)})
    :ok = TCPValidator.drain(a)

    state_a = TCPValidator.state(a)
    assert MapSet.member?(Map.get(state_a.precommits, bh2, MapSet.new()), 1)
  end

  test "a forged signature arriving over TCP is rejected by the receiver" do
    keys = [Auth.keypair(), Auth.keypair()]

    validators = %{
      0 => %{pubkey: Enum.at(keys, 0).public},
      1 => %{pubkey: Enum.at(keys, 1).public}
    }

    {:ok, a} =
      TCPValidator.start_link(Validator.new_node(0, 2, validators, Enum.at(keys, 0).secret, %{}))

    {:ok, b} =
      TCPValidator.start_link(Validator.new_node(1, 2, validators, Enum.at(keys, 1).secret, %{}))

    on_exit(fn ->
      kill(a)
      kill(b)
    end)

    :ok = TCPValidator.connect(a, 1, {127, 0, 0, 1}, TCPValidator.port(b))

    # Forged: claims voter 1 but signed with A's key; B must discard it.
    bh = <<7>>
    forged = signed_precommit(Enum.at(keys, 0).secret, 1, bh)
    :ok = TCPValidator.send(a, 1, {:precommit, forged})
    :ok = TCPValidator.drain(b)

    state_b = TCPValidator.state(b)
    assert Map.get(state_b.precommits, bh, MapSet.new()) |> MapSet.size() == 0
  end
end
