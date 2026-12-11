defmodule BeamBft.Application do
  @moduledoc """
  OTP supervision tree for BEAM-BFT.

      BeamBft.Supervisor
      ├── BeamBft.ValidatorSupervisor   (DynamicSupervisor hosting validator GenServers)
      └── BeamBft.Registry              (name registry for validator processes and CRDT replicas)
  """

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {DynamicSupervisor, name: BeamBft.ValidatorSupervisor, strategy: :one_for_one},
      {Registry, keys: :unique, name: BeamBft.Registry}
    ]

    opts = [strategy: :one_for_one, name: BeamBft.Supervisor]
    Supervisor.start_link(children, opts)
  end
end
