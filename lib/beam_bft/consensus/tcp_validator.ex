defmodule BeamBft.Consensus.TCPValidator do
  @moduledoc """
  A validator node that exchanges consensus messages over the real `TCPTransport`.

  Each `TCPValidator` owns a `Validator` state machine and a listening
  `TCPTransport`. Peers can be connected over TCP (`connect/4`), and signed
  consensus envelopes (`proposal`/`prevote`/`precommit`) are sent with `send/3`
  and applied to the local state machine on `drain/1`. This is the deployment
  path that wires the BFT protocol onto a real network (the deterministic
  `ChaosRouter` remains the reproducible reference model).
  """

  use GenServer

  alias BeamBft.Consensus.{Block, Validator}
  alias BeamBft.Network.TCPTransport

  @type t :: GenServer.server()

  # -- Client API ------------------------------------------------------------

  @doc "Starts a TCP validator wrapping a `Validator` state machine."
  @spec start_link(Validator.t()) :: GenServer.on_start()
  def start_link(validator_state), do: GenServer.start_link(__MODULE__, validator_state)

  @spec port(t()) :: non_neg_integer()
  def port(tcp_validator), do: GenServer.call(tcp_validator, :port)

  @spec state(t()) :: Validator.t()
  def state(tcp_validator), do: GenServer.call(tcp_validator, :state)

  @doc "Opens a TCP socket to a peer `(id)@host:port` and remembers it."
  @spec connect(t(), term(), :inet.ip_address() | :inet.hostname(), :inet.port_number()) ::
          :ok
  def connect(tcp_validator, peer_id, host, port),
    do: GenServer.call(tcp_validator, {:connect, peer_id, host, port})

  @doc "Sends a signed consensus envelope to the connected peer `peer_id` over TCP."
  @spec send(t(), term(), term()) :: :ok
  def send(tcp_validator, peer_id, envelope),
    do: GenServer.call(tcp_validator, {:send, peer_id, envelope})

  @doc "Applies every envelope received over TCP since the last drain to the state machine."
  @spec drain(t()) :: :ok
  def drain(tcp_validator), do: GenServer.call(tcp_validator, :drain)

  @doc "Applies an envelope directly to the local state (e.g. a node's own vote)."
  @spec apply_local(t(), term()) :: :ok
  def apply_local(tcp_validator, envelope),
    do: GenServer.call(tcp_validator, {:apply_local, envelope})

  @doc "Stops the validator and its transport."
  @spec stop(t()) :: :ok
  def stop(tcp_validator), do: GenServer.stop(tcp_validator)

  # -- Server ----------------------------------------------------------------

  @impl true
  def init(validator_state) do
    {:ok, transport} = TCPTransport.start_link(port: 0)

    {:ok,
     %{
       vstate: validator_state,
       transport: transport,
       port: TCPTransport.listen_port(transport),
       peers: %{}
     }}
  end

  @impl true
  def handle_call(:port, _from, state), do: {:reply, state.port, state}
  def handle_call(:state, _from, state), do: {:reply, state.vstate, state}

  def handle_call({:connect, peer_id, host, port}, _from, state) do
    {:ok, socket} = TCPTransport.connect(host, port)
    {:reply, :ok, %{state | peers: Map.put(state.peers, peer_id, socket)}}
  end

  def handle_call({:send, peer_id, envelope}, _from, state) do
    socket = Map.fetch!(state.peers, peer_id)
    :ok = TCPTransport.deliver(socket, envelope)
    {:reply, :ok, state}
  end

  def handle_call(:drain, _from, state) do
    # The peer's frame may not have been delivered by the async read loop yet, so
    # poll briefly until envelopes arrive (bounded by a timeout).
    deadline = System.monotonic_time(:millisecond) + 1000
    {:reply, :ok, %{state | vstate: drain(state.vstate, state.transport, deadline)}}
  end

  def handle_call({:apply_local, envelope}, _from, state) do
    {:reply, :ok, %{state | vstate: apply_envelope(state.vstate, envelope)}}
  end

  @impl true
  def terminate(_reason, state) do
    if Process.alive?(state.transport), do: TCPTransport.stop(state.transport)
    :ok
  end

  defp drain(vstate, transport, deadline) do
    if System.monotonic_time(:millisecond) >= deadline do
      vstate
    else
      case TCPTransport.flush(transport) do
        [] ->
          Process.sleep(10)
          drain(vstate, transport, deadline)

        envelopes ->
          Enum.reduce(envelopes, vstate, &apply_envelope(&2, &1))
      end
    end
  end

  defp apply_envelope(vstate, {:commit, %Block.Block{} = block}) do
    Validator.apply_commit(vstate, block, length(vstate.log) + 1)
  end

  defp apply_envelope(vstate, :advance), do: Validator.advance_round(vstate)

  defp apply_envelope(vstate, {:proposal, _} = envelope) do
    {next, _out} = Validator.handle(vstate, envelope)
    next
  end

  defp apply_envelope(vstate, {:prevote, _} = envelope) do
    {next, _out} = Validator.handle(vstate, envelope)
    next
  end

  defp apply_envelope(vstate, {:precommit, _} = envelope) do
    {next, _out} = Validator.handle(vstate, envelope)
    next
  end
end
