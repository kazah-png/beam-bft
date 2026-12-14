defmodule BeamBft.MixProject do
  use Mix.Project

  @version "0.1.10"

  def project do
    [
      app: :beam_bft,
      version: @version,
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description: description(),
      docs: [main: "readme", extras: ["README.md"]]
    ]
  end

  def application do
    [
      mod: {BeamBft.Application, []},
      extra_applications: [:logger, :crypto]
    ]
  end

  # Zero external consensus or database libraries by design:
  # every primitive is implemented in-tree on the Erlang/OTP `:crypto`,
  # `:rand`, `Registry` and `DynamicSupervisor` built-ins.
  defp deps, do: []

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp description do
    "BEAM-BFT: Byzantine fault-tolerant consensus (N = 3f + 1, quorum 2f + 1), " <>
      "delta-state CRDTs, a deterministic chaos network simulator, and a " <>
      "Wing & Gong / Knossos linearizability verifier."
  end
end
