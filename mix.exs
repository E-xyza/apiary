defmodule Apiary.MixProject do
  use Mix.Project

  def project do
    [
      app: :apiary,
      version: "0.1.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps()
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger]
    ]
  end

  # test/support holds protocol impls used by tests. They must compile with lib (before
  # protocol consolidation), not as .exs, or the impls are orphaned.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:req, "~> 0.5"},
      {:json_ptr, "~> 1.3"},
      {:yaml_elixir, "~> 2.9"},
      {:protoss, "~> 1.1.0"},
      {:exonerate, "~> 1.2", runtime: false},
      # Req's `plug:` test adapter
      {:plug, "~> 1.16", only: :test}
    ]
  end
end
