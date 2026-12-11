defmodule BeamBft.Network.TCPTransport do
  @moduledoc """
  A real TCP transport for live clusters, complementary to the deterministic
  `ChaosRouter` (which remains the reference model for reproducible chaos tests).

  Every consensus message is an `envelope` — a `{message_type, payload}` tuple —
  that is `term_to_binary`-encoded and carried as a length-prefixed frame
  (`gen_tcp packet: 4`). A `TCPTransport` process owns one listening socket on an
  ephemeral port, accepts any number of peers, and accumulates the envelopes it
  receives so a caller can assert on them deterministically.

  Delivery primitives:

    * `deliver/2`      — send one envelope on a connected socket
    * `broadcast/2`    — fan-out the same envelope to many connected sockets
  """

  use GenServer

  @type socket :: term()
  @type envelope :: {:proposal | :prevote | :precommit | :commit, term()}
  @type t :: GenServer.server()

  # -- Client API ------------------------------------------------------------

  @doc "Starts a `TCPTransport` listening on an ephemeral (or requested) port."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts)

  @doc "The actual listening port (resolves port `0` to a real ephemeral port)."
  @spec listen_port(t()) :: non_neg_integer()
  def listen_port(transport), do: GenServer.call(transport, :listen_port)

  @doc "Envelopes received so far, in arrival order."
  @spec messages(t()) :: [envelope()]
  def messages(transport), do: GenServer.call(transport, :messages)

  @doc "Returns and clears the received envelopes (drain)."
  @spec flush(t()) :: [envelope()]
  def flush(transport), do: GenServer.call(transport, :flush)

  @doc "Opens a client socket to `host:port`."
  @spec connect(:inet.ip_address() | :inet.hostname(), :inet.port_number()) ::
          {:ok, socket()} | {:error, term()}
  def connect(host, port),
    do: :gen_tcp.connect(host, port, [:binary, packet: 4, active: false, nodelay: true])

  @doc "Sends a single consensus envelope over a connected socket."
  @spec deliver(socket(), envelope()) :: :ok | {:error, term()}
  def deliver(socket, envelope), do: :gen_tcp.send(socket, :erlang.term_to_binary(envelope))

  @doc "Fans out a consensus envelope to every connected socket."
  @spec broadcast([socket()], envelope()) :: :ok
  def broadcast(sockets, envelope) do
    Enum.each(sockets, &deliver(&1, envelope))
    :ok
  end

  @doc "Closes the transport and its sockets."
  @spec stop(t()) :: :ok
  def stop(transport), do: GenServer.stop(transport)

  # -- Server ----------------------------------------------------------------

  @impl true
  def init(opts) do
    port = Keyword.get(opts, :port, 0)

    {:ok, listen_socket} =
      :gen_tcp.listen(port, [:binary, packet: 4, active: false, reuseaddr: true])

    {:ok, actual_port} = :inet.port(listen_socket)

    listener = self()
    _acceptor = spawn(fn -> accept_loop(listen_socket, listener) end)

    {:ok, %{listen_socket: listen_socket, port: actual_port, messages: []}}
  end

  @impl true
  def handle_call(:listen_port, _from, state), do: {:reply, state.port, state}

  def handle_call(:messages, _from, state),
    do: {:reply, Enum.reverse(state.messages), state}

  def handle_call(:flush, _from, state),
    do: {:reply, Enum.reverse(state.messages), %{state | messages: []}}

  @impl true
  def handle_cast({:message, _socket, envelope}, state) do
    {:noreply, %{state | messages: [envelope | state.messages]}}
  end

  @impl true
  def terminate(_reason, state) do
    _ = :gen_tcp.close(state.listen_socket)
    :ok
  end

  # -- Transport loop --------------------------------------------------------

  defp accept_loop(listen_socket, listener) do
    case :gen_tcp.accept(listen_socket, :infinity) do
      {:ok, socket} ->
        spawn(fn -> read_loop(socket, listener) end)
        accept_loop(listen_socket, listener)

      {:error, :closed} ->
        :ok

      {:error, _reason} ->
        accept_loop(listen_socket, listener)
    end
  end

  defp read_loop(socket, listener) do
    case :gen_tcp.recv(socket, 0, :infinity) do
      {:ok, data} ->
        envelope = :erlang.binary_to_term(data)
        GenServer.cast(listener, {:message, socket, envelope})
        read_loop(socket, listener)

      {:error, _reason} ->
        :ok
    end
  end
end
