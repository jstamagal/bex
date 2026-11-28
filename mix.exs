defmodule Bex.MixProject do
  use Mix.Project

  def project do
    [
      app: :bex,
      version: "0.1.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      test_ignore_filters: [~r{^test/fixtures/}],
      deps: deps()
    ]
  end

  def application do
    [
      extra_applications: [:logger, :ssl, :crypto],
      mod: {Bex.Application, []}
    ]
  end

  defp deps do
    [
      {:ex_ratatui, "~> 0.21.0"}
    ]
  end
end
