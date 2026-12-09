defmodule Understudy.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/rolandlluka/understudy"

  def project do
    [
      app: :understudy,
      version: @version,
      elixir: "~> 1.15",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      description: "Runs an AI call, or any call that may fail, with a deadline and a fallback.",
      package: package(),
      source_url: @source_url
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {Understudy.Application, []}
    ]
  end

  def cli do
    [preferred_envs: [precommit: :test]]
  end

  defp deps do
    [
      {:telemetry, "~> 1.2"}
    ]
  end

  defp aliases do
    [precommit: ["compile --warnings-as-errors", "format --check-formatted", "test"]]
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url}
    ]
  end
end
