defmodule Chronopack.MixProject do
  use Mix.Project

  def project do
    [
      app: :chronopack,
      version: "0.3.1",
      elixir: "~> 1.15",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description: description(),
      package: package(),
      name: "Chronopack",
      source_url: "https://github.com/example/chronopack",
      docs: [
        main: "Chronopack",
        extras: ["README.md"]
      ]
    ]
  end

  def application do
    [
      extra_applications: [:logger]
    ]
  end

  defp deps do
    [
      {:ex_doc, "~> 0.31", only: :dev, runtime: false}
    ]
  end

  defp description do
    "High-performance time-series data compression using delta encoding and Gorilla XOR compression."
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => "https://github.com/example/chronopack"}
    ]
  end
end
