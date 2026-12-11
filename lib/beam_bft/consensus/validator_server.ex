defmodule BeamBft.Consensus.ValidatorServer do
  @moduledoc """
  OTP `GenServer` host for a single validator.

  It wraps the pure `BeamBft.Consensus.Validator` state machine so that a live
  cluster is genuinely a set of supervised processes. Inbound consensus messages
  are delivered via `deliver/2` (a synchronous `GenServer.call`, so a driver can
  keep the whole cluster deterministic for testing), and the process carries the
  complete BFT state: votes, locks, evidence and the replicated KV machine.
  """

  use GenServer

  alias BeamBft.Consensus.{Block, Validator}

  defstruct vstate: nil, peers: %{}

  # -- Client API ------------------------------------------------------------

  @doc "Starts a `ValidatorServer` wrapping an initial `Validator` state."
  @spec start_link(term()) :: GenServer.on_start()
  def start_link({init_state} = _arg) do
    GenServer.start_link(__MODULE__, init_state)
  end

  @doc "Registers the map of peer `{id => pid}` used for gossip."
  def register_peers(pid, peers), do: GenServer.call(pid, {:register_peers, peers})

  @doc "Delivers an inbound consensus message to the validator."
  @spec deliver(pid(), term()) :: {:ok, term()}
  def deliver(pid, msg), do: GenServer.call(pid, {:deliver, msg})

  @doc "Asks the validator for its signed proposal for the current round."
  def propose(pid), do: GenServer.call(pid, :propose)

  @doc "Asks the validator to produce its prevote for the current round."
  def prevote(pid), do: GenServer.call(pid, :prevote)

  @doc "Asks the validator to produce its precommit for the current round (locking)."
  def precommit(pid), do: GenServer.call(pid, :precommit)

  @doc "Applies a committed block to the validator (WAL + SMR + height advance)."
  def apply_commit(pid, block, now), do: GenServer.call(pid, {:apply_commit, block, now})

  @doc "Advances the validator to the next round."
  def advance(pid), do: GenServer.call(pid, :advance)

  @doc "Reads a snapshot of the validator state."
  def state(pid), do: GenServer.call(pid, :state)

  # -- Server ----------------------------------------------------------------

  @impl true
  def init(init_state) do
    {:ok, %__MODULE__{vstate: init_state}}
  end

  @impl true
  def handle_call({:register_peers, peers}, _from, s), do: {:reply, :ok, %{s | peers: peers}}

  def handle_call({:deliver, {:proposal, _} = msg}, _from, state) do
    {vstate, _out} = Validator.handle(state.vstate, msg)
    {:reply, {:ok, :proposal}, %{state | vstate: vstate}}
  end

  def handle_call({:deliver, {:prevote, _} = msg}, _from, state) do
    {vstate, _out} = Validator.handle(state.vstate, msg)
    {:reply, {:ok, :prevote}, %{state | vstate: vstate}}
  end

  def handle_call({:deliver, {:precommit, _} = msg}, _from, state) do
    {vstate, _out} = Validator.handle(state.vstate, msg)
    {:reply, {:ok, :precommit}, %{state | vstate: vstate}}
  end

  def handle_call(:propose, _from, state) do
    {vstate, proposal} = Validator.propose(state.vstate)
    {:reply, proposal, %{state | vstate: vstate}}
  end

  def handle_call(:prevote, _from, state) do
    {:reply, {:prevote, Validator.prevote_for(state.vstate)}, state}
  end

  def handle_call(:precommit, _from, state) do
    {vstate, pc} = Validator.precommit_for(state.vstate)
    {:reply, {:precommit, pc}, %{state | vstate: vstate}}
  end

  def handle_call({:apply_commit, %Block.Block{} = block, now}, _from, state) do
    vstate = Validator.apply_commit(state.vstate, block, now)
    {:reply, :ok, %{state | vstate: vstate}}
  end

  def handle_call(:advance, _from, state) do
    {:reply, :ok, %{state | vstate: Validator.advance_round(state.vstate)}}
  end

  def handle_call(:state, _from, state), do: {:reply, state.vstate, state}
end
