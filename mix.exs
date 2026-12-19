defmodule Filament.MixProject do
  use Mix.Project

  def project do
    [
      app: :filament,
      version: "0.6.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps(),
      dialyzer: [plt_add_apps: [:mix, :ex_unit]],
      docs: docs(),
      package: package(),
      elixirc_paths: elixirc_paths(Mix.env()),
      test_paths: test_paths(Mix.env())
    ]
  end

  # Examples are compiled and tested as part of the root `mix test` (their
  # sources are mixed into elixirc_paths/test_paths in :test env). This alias
  # exercises each example as a *standalone* Mix project — deps resolution,
  # mix.exs validity, compile under its own dependency closure — which the
  # integrated path does not cover.
  defp aliases do
    [
      "examples.compile": &examples_compile/1
    ]
  end

  defp examples_compile(_args) do
    examples = ~w(cart collaboration inventory todo)

    Enum.each(examples, fn name ->
      cwd = Path.expand("examples/#{name}", __DIR__)
      Mix.shell().info("==> examples/#{name}: mix deps.get + mix compile")
      run_in!(cwd, ["deps.get"])
      run_in!(cwd, ["compile", "--warnings-as-errors"])
    end)
  end

  defp run_in!(cwd, args) do
    {_, status} = System.cmd("mix", args, cd: cwd, into: IO.stream(:stdio, :line))

    if status != 0 do
      Mix.raise("examples build failed in #{cwd} (mix #{Enum.join(args, " ")} → #{status})")
    end
  end

  # Include test/support (fixtures) and examples for compile verification in test env
  defp elixirc_paths(:test),
    do: [
      "lib",
      "test/support",
      "examples/todo/lib",
      "examples/cart/lib",
      "examples/inventory/lib",
      "examples/collaboration/lib"
    ]

  defp elixirc_paths(_), do: ["lib"]

  defp test_paths(:test),
    do: ["test", "examples/cart/test", "examples/collaboration/test", "examples/inventory/test", "examples/todo/test"]

  defp test_paths(_), do: ["test"]

  # Configure test paths to avoid ExUnit warnings for fixture/support files
  def cli do
    [
      preferred_cli_env: [test: :test]
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger, :phoenix_live_view]
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      # Development and quality tools
      {:benchee, "~> 1.3", only: :dev, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.36", only: [:dev, :docs], runtime: false},
      {:styler, "~> 1.4", only: [:dev, :test], runtime: false},
      # HTML parsing — used by Filament.Test; consumers must add {:floki, ">= 0.0.0", only: :test}
      {:floki, ">= 0.0.0", optional: true},
      # Phoenix LiveView dependencies for runtime and testing
      {:phoenix, "~> 1.7"},
      # Filament builds on LiveView's tag tokenizer and diff structures, which
      # may change in any release: the tokenizer did in 1.2.17. CI tests the
      # locked version and the last before that change. Widen this after
      # testing each minor.
      {:phoenix_live_view, "~> 1.2.0"},
      {:phoenix_html, "~> 4.0"},
      {:plug, "~> 1.16"},
      {:plug_cowboy, "~> 2.7", only: :test},
      # Phoenix.LiveViewTest parses HTML with it
      {:lazy_html, "~> 0.1", only: :test}
    ]
  end

  defp docs do
    [
      main: "Filament",
      extras: [
        "README.md",
        "CHANGELOG.md",
        "CONTRIBUTING.md",
        "guides/getting-started.md",
        "guides/observables.md",
        "guides/cells.md",
        "guides/events.md",
        "guides/hooks.md",
        "guides/testing.md",
        "guides/module-organization.md",
        "guides/migration-guide.md"
      ],
      # The changelog names APIs that have since been removed or hidden.
      skip_undefined_reference_warnings_on: ["CHANGELOG.md"],
      # Internal modules the module-organization guide describes by name.
      skip_code_autolink_to: [
        "Filament.Fiber",
        "Filament.FiberTree",
        "Filament.FiberTree.t/0",
        "Filament.HTMLEngine",
        "Filament.Reconciler",
        "Filament.RenderContext",
        "Filament.Renderer",
        "Filament.Renderer.walk_vnode/2",
        "Filament.TagEngine",
        "Filament.TagEngine.compile/2",
        "Filament.VNode",
        "Filament.VNode.t/0",
        "Filament.VNodeCompiler",
        "Filament.LiveView.dispatch_filament_event/3"
      ],
      groups_for_modules: [
        Components: [Filament.Component, Filament.Defcomponent, Filament.SigilF, Filament.KeyModifiers],
        Hooks: [Filament.Hooks],
        Observables: [Filament.Observable, Filament.Observable.GenServer],
        Cells: [Filament.Cell],
        Core: [Filament.Core],
        LiveView: [Filament.LiveView]
      ]
    ]
  end

  defp package do
    [
      description: "JSX-like LiveView components — events as closures, state as hooks, servers as observables",
      licenses: ["MIT"],
      links: %{"GitHub" => "https://github.com/jallum/filament"},
      files: ~w(lib priv .formatter.exs mix.exs README.md CHANGELOG.md LICENSE CONTRIBUTING.md guides)
    ]
  end
end
