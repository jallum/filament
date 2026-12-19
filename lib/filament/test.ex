defmodule Filament.Test do
  @moduledoc """
  Rung 2 test API for Filament components.

  Mount a component in isolation, drive it with simulated events, assert on rendered HTML.
  No WebSocket required.

  Example:

      import Filament.Test

      {:ok, stub} = Filament.Test.Stub.start(fn _ -> %{count: 0} end)

      {:ok, view} = mount(Counter, %{server: stub})
      assert render_text(view) =~ "Count: 0"

      {:ok, view} = click(view, "button")
      assert render_text(view) =~ "Count: 1"
  """

  alias Phoenix.HTML.Engine, as: HTMLEngine
  alias Phoenix.LiveView.Rendered

  @compile {:no_warn_undefined, [Floki]}

  @host_messages [:filament_set_state, :cell_update, :cell_updates, :cell_resubscribe]

  defstruct [
    :component,
    :props,
    :fiber_tree,
    :rendered,
    :rendered_html,
    :owner_pid,
    cells: %{}
  ]

  @type t :: %__MODULE__{
          component: module(),
          props: map(),
          fiber_tree: map(),
          rendered: Rendered.t(),
          rendered_html: String.t(),
          owner_pid: pid(),
          cells: %{term() => pid()}
        }

  # ── Floki availability check ──────────────────────────────────────────────

  defp require_floki! do
    Code.ensure_loaded?(Floki) ||
      raise """
      Filament.Test requires :floki. Add to your mix.exs:

          {:floki, "~> 0.38", only: :test}
      """
  end

  # ── Public API ────────────────────────────────────────────────────────────

  @doc """
  Mount `component` with `props`. Returns `{:ok, view}`. As with `update/1`,
  it renders until no Filament message is left, so state the mount's
  effects set shows in the view.

  A view belongs to the process that mounts it: state and cell updates
  arrive in that process's mailbox, so mount one view per process.

  ## Options

    * `:cells` - `%{server => stub_pid}`. A `Filament.Observable.GenServer`
      source for `server` subscribes to the stub instead, while calls the
      component makes to `server` itself still reach the real server. Use it
      when a component both reads a server and subscribes to it through a
      domain hook built from the same prop:

          {:ok, stub} = Filament.Test.Stub.start(fn _ -> {:loading, %{phase: :scanning}} end)
          view = mount!(QueuePage, %{catalog: catalog}, cells: %{catalog => stub})

      The key is the server as the source holds it: the pid, name or
      `{:via, ...}` tuple passed to `cell/1`.

    * `:static` - `true` renders as a LiveView's static (HTTP) render does:
      `use_value/2` reads each source's current value without subscribing,
      `use_source/1,2` factories aren't called, and effects don't run. Use it
      to check a page's initial HTML and that its static render starts
      nothing. The view holds that one render; there is no live process
      behind it to send events to.
  """
  @spec mount(component :: module(), props :: map(), opts :: keyword()) :: {:ok, t()}
  def mount(component, props, opts \\ []) do
    owner_pid = self()
    cells = Map.new(Keyword.get(opts, :cells, %{}))
    static? = Keyword.get(opts, :static, false)
    sources = if static?, do: :current, else: :subscribe

    {tree, rendered, pending_effects} =
      Filament.Reconciler.mount(component, props, owner_pid: owner_pid, cells: cells, sources: sources)

    tree = if static?, do: tree, else: run_effects(tree, pending_effects)

    html = walked_to_string(rendered)

    view = %__MODULE__{
      component: component,
      props: props,
      fiber_tree: tree,
      rendered: rendered,
      rendered_html: html,
      owner_pid: owner_pid,
      cells: cells
    }

    # Rendered already: apply only what its effects sent.
    if static?, do: {:ok, view}, else: {:ok, flush_messages(view, 2)}
  end

  @doc "Return the rendered HTML as a plain string (with HTML tags stripped)."
  @spec render_text(t()) :: String.t()
  def render_text(%__MODULE__{rendered_html: html}) do
    require_floki!()

    html
    |> Floki.parse_fragment!()
    |> Floki.text()
    |> String.trim()
  end

  @doc """
  Return true if the element matching `selector` has CSS class `class_name`.
  Raises if selector matches no elements.
  """
  @spec has_class?(t(), selector :: String.t(), class_name :: String.t()) :: boolean()
  def has_class?(%__MODULE__{rendered_html: html}, selector, class_name) do
    require_floki!()

    html
    |> Floki.parse_fragment!()
    |> Floki.find(selector)
    |> case do
      [] ->
        raise "has_class?: no element matched selector #{inspect(selector)}"

      elements ->
        Enum.any?(elements, fn el ->
          class_attr = el |> Floki.attribute("class") |> List.first() || ""
          class_name in String.split(class_attr, ~r/\s+/, trim: true)
        end)
    end
  end

  @doc """
  Simulate a click on the element matching `selector`.
  Finds the `phx-click` attribute, dispatches the event handler, flushes resulting
  state updates, and re-renders. Returns `{:ok, updated_view}` or `{:error, reason}`.

  A handler taking a push function, as `Filament.Experimental.Hooks.use_event_ref/1`
  allows, sends `{:push_event, event, payload}` to the test process for each
  push, where LiveView would call `Phoenix.LiveView.push_event/3`.

  A click on an `<a navigate>` or `<a patch>` link is a navigation, which
  `navigations/1` returns, as it does `Filament.Hooks.use_navigate/0`'s:

      view = click!(view, "a.next")
      assert navigations(view) == [[patch: "/?page=2"]]
  """
  @spec click(t(), selector :: String.t()) :: {:ok, t()} | {:error, term()}
  def click(%__MODULE__{} = view, selector) do
    require_floki!()

    case find_event_ref(view.rendered_html, selector, "phx-click") do
      {:ok, ref} ->
        dispatch_event(view, ref, %{})

      {:error, {:no_attribute, _, _}} = err ->
        case live_link(view.rendered_html, selector) do
          {:ok, opts} ->
            send(self(), {:filament_navigate, opts})
            {:ok, view}

          :error ->
            err
        end

      {:error, _} = err ->
        err
    end
  end

  # The navigation an `<a navigate>` or `<a patch>` link asks for, as
  # `use_navigate/0`'s options.
  defp live_link(html, selector) do
    [link | _] = html |> Floki.parse_fragment!() |> Floki.find(selector)

    with [kind] when kind in ["redirect", "patch"] <- Floki.attribute(link, "data-phx-link"),
         [to] <- Floki.attribute(link, "href") do
      kind = if kind == "redirect", do: :navigate, else: :patch
      replace = Floki.attribute(link, "data-phx-link-state") == ["replace"]
      {:ok, if(replace, do: [{kind, to}, replace: true], else: [{kind, to}])}
    else
      _ -> :error
    end
  end

  @doc """
  Simulate a form submission on the element matching `selector` with `params`.
  Finds the `phx-submit` attribute on the form, dispatches the handler with params,
  flushes state updates, re-renders. Returns `{:ok, updated_view}` or `{:error, reason}`.
  """
  @spec submit(t(), selector :: String.t(), params :: map()) ::
          {:ok, t()} | {:error, term()}
  def submit(%__MODULE__{} = view, selector, params \\ %{}) do
    require_floki!()

    case find_event_ref(view.rendered_html, selector, "phx-submit") do
      {:ok, ref} -> dispatch_event(view, ref, params)
      {:error, _} = err -> err
    end
  end

  @doc """
  Simulate a keydown event.

  Two forms:

    * `key_down(view, key, opts \\\\ [])` — window-level (`on_key`). Finds the
      first `phx-hook="FilamentKey"` element and dispatches with modifier opts:
      `ctrl: true`, `shift: true`, `alt: true`, `meta: true`.

    * `key_down(view, selector, key)` — element-scoped (`on_keydown`). Finds
      the element matching `selector`, dispatches with `%{"key" => key}`.

  Both flush state updates and re-render. Return `{:ok, updated_view}` or
  `{:error, reason}`.
  """
  @spec key_down(t(), String.t(), keyword()) :: {:ok, t()} | {:error, term()}
  @spec key_down(t(), String.t(), String.t()) :: {:ok, t()} | {:error, term()}
  def key_down(view, key_or_selector, opts_or_key \\ [])

  def key_down(%__MODULE__{} = view, key, opts) when is_list(opts) do
    require_floki!()

    wires =
      view.rendered_html
      |> Floki.parse_fragment!()
      |> Floki.attribute("[phx-hook=FilamentKey]", "data-filament-wire")

    params = %{
      "key" => key,
      "ctrl" => Keyword.get(opts, :ctrl, false),
      "shift" => Keyword.get(opts, :shift, false),
      "alt" => Keyword.get(opts, :alt, false),
      "meta" => Keyword.get(opts, :meta, false)
    }

    case wires do
      [] -> {:error, :no_window_keydown_handler}
      [wire | _] -> dispatch_event(view, "filament:" <> wire, params)
    end
  end

  def key_down(%__MODULE__{} = view, selector, key) when is_binary(key) do
    require_floki!()

    case find_event_ref(view.rendered_html, selector, "phx-keydown") do
      {:ok, ref} -> dispatch_event(view, ref, %{"key" => key})
      {:error, _} = err -> err
    end
  end

  @doc """
  Simulate a change event on the element matching `selector` with `params`.
  Finds the `phx-change` attribute, dispatches the handler with params,
  flushes state updates, re-renders. Returns `{:ok, updated_view}` or `{:error, reason}`.
  """
  @spec change(t(), selector :: String.t(), params :: map()) :: {:ok, t()} | {:error, term()}
  def change(%__MODULE__{} = view, selector, params) do
    require_floki!()

    case find_event_ref(view.rendered_html, selector, "phx-change") do
      {:ok, ref} -> dispatch_event(view, ref, params)
      {:error, _} = err -> err
    end
  end

  @doc """
  Simulate a blur event on the element matching `selector`.
  Finds the `phx-blur` attribute, dispatches the handler, flushes state updates,
  re-renders. Returns `{:ok, updated_view}` or `{:error, reason}`.
  """
  @spec blur(t(), selector :: String.t()) :: {:ok, t()} | {:error, term()}
  def blur(%__MODULE__{} = view, selector) do
    require_floki!()

    case find_event_ref(view.rendered_html, selector, "phx-blur") do
      {:ok, ref} -> dispatch_event(view, ref, %{})
      {:error, _} = err -> err
    end
  end

  # ── Bang variants ─────────────────────────────────────────────────────────

  @doc "Like `mount/3` but returns the view directly."
  @spec mount!(module(), map(), keyword()) :: t()
  def mount!(component, props, opts \\ []) do
    {:ok, view} = mount(component, props, opts)
    view
  end

  @doc """
  Merges `props` into the root component's props and renders it again, as
  `Filament.LiveView.put_props/2` does in a view. Components keep their
  state, and children whose props are unchanged are reused:

      view = mount!(Exclude, %{id: 13})
      view = put_props(view, excluded: true)
  """
  @spec put_props(t(), map() | keyword()) :: t()
  def put_props(%__MODULE__{} = view, props) when is_map(props) or is_list(props),
    do: flush_messages(%{view | props: Enum.into(props, view.props)})

  @doc """
  Unmount the view's components: run their effect cleanups and end their
  subscriptions.
  """
  @spec unmount(t()) :: :ok
  def unmount(%__MODULE__{fiber_tree: tree}), do: Filament.Reconciler.unmount(tree)

  @doc """
  The head the view's components declare with `Filament.Hooks.use_head/1`:
  its `:title`, `:canonical` and `:meta`, the deepest declaration of each
  winning, as the page's would.

      assert declared_head(view).title == "Federal 9mm 115gr · brasscheck.bot"
      assert declared_head(view).meta["description"] =~ "per round"
  """
  @spec declared_head(t()) :: %{title: String.t() | nil, canonical: String.t() | nil, meta: %{String.t() => String.t()}}
  def declared_head(%__MODULE__{fiber_tree: tree}), do: Filament.Head.collect(tree)

  @doc """
  The navigations the view's components asked for with
  `Filament.Hooks.use_navigate/0` since the last call, oldest first, each
  as its options. A view has no page to navigate, so the test checks them:

      view = click!(view, "button.next")
      assert navigations(view) == [[patch: "/?page=2"]]
  """
  @spec navigations(t()) :: [keyword()]
  def navigations(%__MODULE__{}), do: receive_navigations([])

  defp receive_navigations(acc) do
    receive do
      {:filament_navigate, opts} -> receive_navigations([opts | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  @doc "Like `click/2` but returns the view directly, raising on error."
  @spec click!(t(), String.t()) :: t()
  def click!(%__MODULE__{} = view, selector) do
    case click(view, selector) do
      {:ok, view} -> view
      {:error, reason} -> raise "Filament.Test.click!/2 failed: #{inspect(reason)}"
    end
  end

  @doc "Like `submit/3` but returns the view directly, raising on error."
  @spec submit!(t(), String.t(), map()) :: t()
  def submit!(%__MODULE__{} = view, selector, params \\ %{}) do
    case submit(view, selector, params) do
      {:ok, view} -> view
      {:error, reason} -> raise "Filament.Test.submit!/3 failed: #{inspect(reason)}"
    end
  end

  @doc "Like `change/3` but returns the view directly, raising on error."
  @spec change!(t(), String.t(), map()) :: t()
  def change!(%__MODULE__{} = view, selector, params) do
    case change(view, selector, params) do
      {:ok, view} -> view
      {:error, reason} -> raise "Filament.Test.change!/3 failed: #{inspect(reason)}"
    end
  end

  @doc "Like `blur/2` but returns the view directly, raising on error."
  @spec blur!(t(), String.t()) :: t()
  def blur!(%__MODULE__{} = view, selector) do
    case blur(view, selector) do
      {:ok, view} -> view
      {:error, reason} -> raise "Filament.Test.blur!/2 failed: #{inspect(reason)}"
    end
  end

  @doc "Like `key_down/2,3` but returns the view directly, raising on error."
  @spec key_down!(t(), String.t(), keyword()) :: t()
  @spec key_down!(t(), String.t(), String.t()) :: t()
  def key_down!(view, key_or_selector, opts_or_key \\ [])

  def key_down!(%__MODULE__{} = view, key, opts) when is_list(opts) do
    case key_down(view, key, opts) do
      {:ok, view} -> view
      {:error, reason} -> raise "Filament.Test.key_down!/3 failed: #{inspect(reason)}"
    end
  end

  def key_down!(%__MODULE__{} = view, selector, key) when is_binary(key) do
    case key_down(view, selector, key) do
      {:ok, view} -> view
      {:error, reason} -> raise "Filament.Test.key_down!/3 failed: #{inspect(reason)}"
    end
  end

  @doc """
  Apply the Filament messages waiting in the test process's mailbox and
  render, until none are left: state set by effects and cell updates sent
  in the meantime show too. Use it after pushing to a stub, or to let a
  mounted view's effects take hold. Events (`click/2` and the rest) do the
  same after running their handler.

  It doesn't wait for messages not yet sent; see `await/3`.
  """
  @spec update(t()) :: t()
  def update(%__MODULE__{} = view) do
    flush_messages(view)
  end

  @doc """
  Return the view once `fun.(view)` is truthy, applying Filament messages
  as they arrive. Raises `ExUnit.AssertionError` with the view's text if
  `fun` is still falsy after `:timeout` ms (default 1000).

      view = await(view, &(render_text(&1) =~ "3 results"))

  It checks `fun` again on each Filament message, and every `:interval` ms
  (default 50) for a condition on something other than the view.
  """
  @spec await(t(), (t() -> as_boolean(term())), keyword()) :: t()
  def await(%__MODULE__{} = view, fun, opts \\ []) when is_function(fun, 1) do
    opts = Keyword.validate!(opts, timeout: 1_000, interval: 50)
    do_await(update(view), fun, System.monotonic_time(:millisecond) + opts[:timeout], opts)
  end

  defp do_await(view, fun, deadline, opts) do
    remaining = deadline - System.monotonic_time(:millisecond)

    cond do
      fun.(view) ->
        view

      remaining <= 0 ->
        raise ExUnit.AssertionError,
          message: "Filament.Test.await/3 timed out after #{opts[:timeout]}ms. The view renders:\n\n" <> text(view)

      true ->
        receive do
          message when elem(message, 0) in @host_messages ->
            {_status, tree} = Filament.LiveView.apply_message(view.fiber_tree, message)
            do_await(flush_messages(%{view | fiber_tree: tree}), fun, deadline, opts)
        after
          min(opts[:interval], remaining) -> do_await(flush_messages(view), fun, deadline, opts)
        end
    end
  end

  defp text(%__MODULE__{rendered_html: html} = view) do
    if Code.ensure_loaded?(Floki), do: render_text(view), else: html
  end

  @doc """
  Calls `assertion_fn` every `:interval` ms (default 50) until it returns a
  truthy value without raising `ExUnit.AssertionError`, and returns `:ok`.
  After `:timeout` ms (default 1000) it raises the last assertion's error,
  or an `ExUnit.AssertionError` if the function returned a falsy value.

  Use it to wait for something other than a view, such as a server:

      eventually(fn -> assert ReadModel.lookup(:toy, 2) == {"two", 1} end)

  To wait for a view and get it back, use `await/3`.
  """
  @spec eventually(assertion_fn :: (-> term()), opts :: keyword()) :: :ok
  def eventually(assertion_fn, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 1_000)
    interval = Keyword.get(opts, :interval, 50)
    deadline = System.monotonic_time(:millisecond) + timeout

    do_eventually(assertion_fn, deadline, interval, timeout)
  end

  defp do_eventually(fun, deadline, interval, original_timeout) do
    failure =
      try do
        if fun.(), do: :ok, else: :falsy
      rescue
        error in ExUnit.AssertionError -> {error, __STACKTRACE__}
      end

    remaining = deadline - System.monotonic_time(:millisecond)

    case failure do
      :ok ->
        :ok

      _ when remaining > 0 ->
        Process.sleep(min(interval, remaining))
        do_eventually(fun, deadline, interval, original_timeout)

      :falsy ->
        raise ExUnit.AssertionError,
          message: "Filament.Test.eventually/2 timed out after #{original_timeout}ms"

      {error, stacktrace} ->
        reraise error, stacktrace
    end
  end

  # ── HTML rendering helpers ────────────────────────────────────────────────

  @doc false
  def rendered_to_string(%Rendered{static: static, dynamic: dynamic}) do
    # Walk the static/dynamic split into iodata. Event-handler registration
    # was already done at render time (Filament.Web.to_rendered bakes wire
    # refs into the static list), so no render-context shim is needed here.
    parts = dynamic.(false)
    static |> interleave(parts) |> IO.iodata_to_binary()
  end

  defp interleave([s | statics], [d | dynamics]) do
    [s, part_to_iodata(d) | interleave(statics, dynamics)]
  end

  defp interleave([s], []), do: [s]
  defp interleave([], []), do: []

  defp part_to_iodata(nil), do: ""
  defp part_to_iodata(s) when is_binary(s), do: s
  defp part_to_iodata({:safe, data}), do: data
  defp part_to_iodata(%Rendered{} = r), do: rendered_to_string(r)
  defp part_to_iodata(list) when is_list(list), do: list
  defp part_to_iodata(other), do: HTMLEngine.encode_to_iodata!(other)

  # Phase 1.2: Reconciler now returns a walked vnode tree (typically
  # `{:rendered_struct, %Rendered{}}` for `~F` components). Unwrap and reuse
  # the existing `rendered_to_string/1` machinery, or convert walked vnodes
  # via `Filament.Web.to_iodata/1` for HTML extraction.
  defp walked_to_string({:rendered_struct, %Rendered{} = r}), do: rendered_to_string(r)

  defp walked_to_string(walked) when is_tuple(walked) do
    walked |> Filament.Web.to_iodata() |> IO.iodata_to_binary()
  end

  defp walked_to_string(%Rendered{} = r), do: rendered_to_string(r)
  defp walked_to_string(other), do: other |> Filament.Web.to_iodata() |> IO.iodata_to_binary()

  # ── Event dispatch helpers ────────────────────────────────────────────────

  defp find_event_ref(html, selector, attr) do
    html
    |> Floki.parse_fragment!()
    |> Floki.find(selector)
    |> case do
      [] ->
        {:error, {:no_element, selector}}

      elements ->
        case Floki.attribute(elements, attr) do
          [] -> {:error, {:no_attribute, attr, selector}}
          [ref | _] -> {:ok, ref}
        end
    end
  end

  defp dispatch_event(view, "filament:" <> ref, params) do
    with {:ok, fiber_id, index} <- Filament.FiberTree.parse_event_ref(ref),
         handler when handler != nil <- Filament.FiberTree.get_event_handler(view.fiber_tree, fiber_id, index) do
      run_handler(handler, view.fiber_tree, {fiber_id, index}, params)
      {:ok, flush_messages(view)}
    else
      nil -> {:error, {:stale_handler, ref}}
      :error -> {:error, {:bad_ref_format, ref}}
    end
  end

  defp dispatch_event(_view, ref, _params) do
    {:error, {:not_filament_event, ref}}
  end

  # As in LiveView, where each push becomes a `push_event/3`.
  defp run_handler(handler, _tree, {fiber_id, index}, params) when is_function(handler, 2) do
    handler.(params, fn event, payload ->
      send(self(), {:push_event, "filament:#{fiber_id}:#{index}:#{event}", payload})
    end)
  end

  defp run_handler(_handler, tree, {fiber_id, index}, params),
    do: Filament.Core.dispatch_event(tree, fiber_id, index, params)

  @max_passes 100

  # Applies waiting messages and renders, again while the render's effects
  # leave more, as the LiveView would across its own messages.
  defp flush_messages(view, pass \\ 1)

  defp flush_messages(_view, pass) when pass > @max_passes do
    raise "Filament.Test: the view kept sending itself messages after #{@max_passes} renders; " <>
            "an effect may set state on every run"
  end

  defp flush_messages(view, pass) do
    case apply_waiting(view, false) do
      {view, applied?} when applied? or pass == 1 -> view |> rerender() |> flush_messages(pass + 1)
      {view, false} -> view
    end
  end

  defp apply_waiting(view, applied?) do
    receive do
      message when elem(message, 0) in @host_messages ->
        {_status, tree} = Filament.LiveView.apply_message(view.fiber_tree, message)
        apply_waiting(%{view | fiber_tree: tree}, true)
    after
      0 -> {view, applied?}
    end
  end

  defp rerender(view) do
    {new_tree, new_rendered, pending_effects} =
      Filament.Reconciler.update(
        view.fiber_tree,
        "root",
        view.props,
        owner_pid: view.owner_pid,
        cells: view.cells
      )

    new_tree = run_effects(new_tree, pending_effects)
    html = walked_to_string(new_rendered)

    %{view | fiber_tree: new_tree, rendered: new_rendered, rendered_html: html}
  end

  # ── Effect runner ─────────────────────────────────────────────────────────

  defp run_effects(tree, []), do: tree

  defp run_effects(tree, pending_effects) do
    {new_tree, _count} = Filament.LiveView.apply_effects(pending_effects, tree)
    new_tree
  end
end
