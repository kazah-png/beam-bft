defmodule BeamBft.Network.TCPTransportTest do
  @moduledoc """
  Real TCP transport over localhost: envelopes round-trip from a client socket to
  the listening transport, framing is length-prefixed, and broadcast fans out to
  every connected peer deterministically.
  """
  use ExUnit.Case, async: true

  alias BeamBft.Network.TCPTransport

  defp new_transport(opts \\ []) do
    {:ok, transport} = TCPTransport.start_link([port: 0] ++ opts)

    on_exit(fn ->
      # The transport is link-linked to the test process, so it may already be
      # gone once the test body returns; the accept loop closes with the socket.
      if Process.alive?(transport), do: TCPTransport.stop(transport)
    end)

    {transport, TCPTransport.listen_port(transport)}
  end

  defp wait_until(fun, timeout \\ 2000) do
    do_wait(fun, System.monotonic_time(:millisecond) + timeout)
  end

  defp do_wait(fun, deadline) do
    if fun.() do
      :ok
    else
      if System.monotonic_time(:millisecond) < deadline do
        Process.sleep(5)
        do_wait(fun, deadline)
      else
        flunk("condition not met before timeout")
      end
    end
  end

  test "a Proposal envelope round-trips from a client to the transport over TCP" do
    {transport, port} = new_transport()

    {:ok, socket} = TCPTransport.connect({127, 0, 0, 1}, port)
    envelope = {:proposal, %{height: 1, round: 0, proposer: 0, hash: "abc"}}

    assert :ok == TCPTransport.deliver(socket, envelope)

    wait_until(fn -> TCPTransport.messages(transport) == [envelope] end)
    assert TCPTransport.messages(transport) == [envelope]
  end

  test "broadcast fans a Precommit envelope out to every connected peer" do
    {transport, port} = new_transport()

    {:ok, s1} = TCPTransport.connect({127, 0, 0, 1}, port)
    {:ok, s2} = TCPTransport.connect({127, 0, 0, 1}, port)

    envelope = {:precommit, %{height: 1, round: 0, block_hash: "xyz"}}
    assert :ok == TCPTransport.broadcast([s1, s2], envelope)

    wait_until(fn -> length(TCPTransport.messages(transport)) == 2 end)
    assert Enum.all?(TCPTransport.messages(transport), &(&1 == envelope))
  end

  test "multiple envelopes are delivered strictly in order" do
    {transport, port} = new_transport()

    {:ok, socket} = TCPTransport.connect({127, 0, 0, 1}, port)

    envelopes = [
      {:prevote, %{height: 1, round: 0, voter: 0, block_hash: "a"}},
      {:prevote, %{height: 1, round: 0, voter: 1, block_hash: "a"}},
      {:precommit, %{height: 1, round: 0, voter: 2, block_hash: "a"}}
    ]

    Enum.each(envelopes, &TCPTransport.deliver(socket, &1))

    wait_until(fn -> length(TCPTransport.messages(transport)) == 3 end)
    assert TCPTransport.messages(transport) == envelopes
  end
end
