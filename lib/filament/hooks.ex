defmodule Filament.Hooks do
  @moduledoc """
  Hooks for Filament components.

  ## Application-facing hooks

  Call these at the top level of `render/1`:

    - `use_state/1` — local mutable state; returns `{value, setter}`
    - `use_source/1,2` — bind a reactive source (optionally keyed); returns a stable handle
    - `use_value/2` — read a projected value from a source and subscribe to its updates
    - `use_effect/2` — side-effect with optional cleanup
    - `use_head/1` — the document's title, canonical URL and meta tags

  ## Pattern: domain hooks

  Application hooks can bind a source and project values without exposing
  transport details to components:

      def use_count(server) do
        source = MyServer.cell(server)
        use_value(source, fn
          :disconnected -> 0
          state -> state.count
        end)
      end

      # In a component:
      count = MyHooks.use_count(server)

  ## Rules of hooks

  1. Only call hooks at the top level of `render/1` — not inside `if`, `case`, or comprehensions.
  2. Hooks must be called during a render pass (a `RenderContext` must be active).
  3. Hook identity is determined by call order (slot index). Conditional hooks corrupt state.
  """

  import Filament.Hooks.Slots

  @doc """
  Identifies the calling component instance as `{owner_pid, fiber_id}`.

  `owner_pid` is the process that hosts the render (the LiveView); `fiber_id`
  names the component within it and is stable across renders. The pair is the
  start of the subscriber term a `Filament.Observable` server receives, so a
  server can key per-component state by it and clear that state in
  `c:Filament.Observable.handle_unsubscribe/2`.
  """
  @spec use_identity() :: {pid() | nil, String.t()}
  def use_identity do
    ctx =
      current_context() ||
        raise ArgumentError, "hook called outside a render pass — hooks may only be called from render/1"

    {ctx.owner_pid, ctx.fiber_id}
  end

  @doc """
  Returns a function that asks the page to change its URL, taking the same
  options as Phoenix's `<.link>`:

    * `patch: path` - the URL changes and the LiveView stays, as
      `Phoenix.LiveView.push_patch/2`; its `handle_params/3` hears the new
      URL, and `Filament.LiveView.own_patch?/1` tells it apart from the
      browser's Back, Forward or a link
    * `navigate: path` - another LiveView in the same `live_session`, as
      `Phoenix.LiveView.push_navigate/2`
    * `href: url` - a full page load, as `Phoenix.LiveView.redirect/2`; a
      URL not starting with `/` is external
    * `replace: true` - with `patch:` or `navigate:`, replaces the browser's
      current history entry instead of adding one

  Call it from an event handler or an effect, not during render. It sends
  the page a message, so the navigation happens once the current event or
  render is done; a static (HTTP) render runs neither, so it never navigates.

      navigate = use_navigate()
      next_page = fn -> navigate.(patch: "/?page=2") end
      ~F"<button on_click={next_page}>Next</button>"

  `Filament.LiveView` applies it. A `Filament.LiveComponent`'s host LiveView
  applies it with `Filament.LiveView.navigate/2`; see `Filament.LiveComponent`.
  In tests, `Filament.Test.navigations/1` returns what was asked for.
  """
  @spec use_navigate() :: (keyword() -> :ok)
  def use_navigate do
    ctx =
      current_context() ||
        raise ArgumentError, "hook called outside a render pass — hooks may only be called from render/1"

    owner_pid = ctx.owner_pid

    fn opts when is_list(opts) ->
      _ = navigation!(opts)

      if is_nil(owner_pid) do
        raise ArgumentError,
              "use_navigate function called but the render had no :owner_pid; " <>
                "Reconciler.mount/3 was invoked without the owner_pid: self() option."
      end

      send(owner_pid, {:filament_navigate, opts})
      :ok
    end
  end

  # `use_navigate/0`'s options as `{kind, to, replace}`. A caller's mistake
  # raises where it navigates, not later in the page.
  @doc false
  @spec navigation!(keyword()) :: {:patch | :navigate | :href, String.t(), boolean()}
  def navigation!(opts) do
    {targets, rest} = Keyword.split(opts, [:patch, :navigate, :href])
    {replace, rest} = Keyword.pop(rest, :replace, false)

    case {targets, rest} do
      {[{kind, to}], []} when is_binary(to) and is_boolean(replace) and not (kind == :href and replace) ->
        {kind, to, replace}

      _ ->
        raise ArgumentError,
              "expected one of patch:, navigate: or href: with a path, and replace: " <>
                "only with patch: or navigate:, got: #{inspect(opts)}"
    end
  end

  @doc ~S"""
  Declares the document's head: its title, canonical URL and meta tags.

      use_head(
        title: "#{product.name} · brasscheck.bot",
        canonical: url(~p"/products/#{product.slug}"),
        meta: [description: product.summary, "og:title": product.name]
      )

  Each component that calls it declares what it knows: a layout the site's
  title and description, a page its own. The deepest declaration of each
  wins, and of siblings the last; a `nil` declares nothing, leaving what's
  above. A meta name beginning `og:` is Open Graph's, a `property`; others
  are a `name`.

  `Filament.LiveView` sets the `page_title` assign to the title, and
  `Phoenix.Component.live_title/1` in the root layout shows it, kept
  current as it changes and across live navigation. The rest the root
  layout renders with `Filament.LiveView.head_tags/1`, on the first page
  load; after that, the page's runtime script keeps them as they change.
  A view that assigns `page_title` in its own `mount/3` keeps it.

  In a `Filament.LiveComponent` it declares nothing: the LiveView hosting
  it owns the head. `Filament.Test.declared_head/1` returns what a view declares.
  """
  @spec use_head(keyword()) :: :ok
  def use_head(opts) when is_list(opts) do
    declaration = Filament.Head.declaration!(opts)
    {index, _previous, _ctx} = use_slot(nil)
    commit_slot(index, {:head, declaration})
    ctx = Process.get(:filament_render_context)
    Process.put(:filament_render_context, %{ctx | head: Filament.Head.merge(ctx.head, declaration)})
    :ok
  end

  @doc """
  Returns the current state value and a setter function.

  On the first render of this fiber, returns {initial, setter}.
  On subsequent renders, returns the most recently set value (or initial if never changed).

  The setter is a closure. Call it from event handlers or effects to trigger a re-render.
  Calling the setter sends a message to the owning LiveView process, which re-renders
  the affected fiber.

  Pass the setter a 1-arity function to compute the new value from the
  current one. A handler sees the value of the render that made it, and
  events can arrive before that render's update is applied, so a new value
  built from the old one belongs in a function:

      on_click={fn -> set_count.(&(&1 + 1)) end}

  A function passed to the setter is always applied, so to keep a function
  as the state, wrap it: `set_callback.(fn _old -> callback end)`.

  Rules: call only at the top level of render/1. Do not call inside conditionals.
  """
  @spec use_state(initial :: term()) :: {value :: term(), setter :: (term() | (term() -> term()) -> :ok)}
  def use_state(initial) do
    {index, previous, ctx} = use_slot(:uninitialized)

    slot =
      case previous do
        {:state, _value, _setter, _token} = slot ->
          slot

        _ ->
          # The token tells this mount's setter from one left by an earlier
          # mount at the same fiber id.
          token = make_ref()
          {:state, initial, build_setter(ctx.fiber_id, index, token, ctx.owner_pid), token}
      end

    commit_slot(index, slot)
    {:state, value, setter, _token} = slot
    {value, setter}
  end

  defp build_setter(fiber_id, slot_index, token, owner_pid) when is_pid(owner_pid) do
    fn new_value ->
      send(owner_pid, {:filament_set_state, fiber_id, slot_index, token, new_value})
      :ok
    end
  end

  defp build_setter(_fiber_id, _slot_index, _token, nil) do
    fn _new_value ->
      raise ArgumentError,
            "use_state setter called but the render had no :owner_pid. " <>
              "This usually means Reconciler.mount/2 or Reconciler.update/3 " <>
              "was invoked without the owner_pid: self() option."
    end
  end

  @doc """
  Schedules a side effect to run after the render completes.

  effect_fn is called after the component renders. It may return a cleanup function
  (zero-arity fn returning :ok or any term) that is called:
  - Before the next time the effect runs (when deps change), OR
  - When the fiber unmounts

  deps controls when the effect re-runs:
  - [] — run once on mount, cleanup on unmount
  - [dep1, dep2] — run when any dep changes (Kernel.== comparison), cleanup before re-run
  - :always — run on every render

  A static (HTTP) render runs no effects: its tree is thrown away without
  unmounting, so a cleanup would never run. The connected render runs them.

  Rules: call only at the top level of render/1.
  """
  @spec use_effect((-> (-> term()) | nil), deps :: [term()] | :always) :: :ok
  def use_effect(effect_fn, deps) when is_function(effect_fn, 0) do
    {index, previous, _ctx} = use_slot(:__unset__)

    if effect_deps_changed?(previous, deps) do
      enqueue_effect(index, effect_fn, deps)
    end

    current_cleanup = extract_cleanup(previous)
    commit_slot(index, {deps, current_cleanup})
    :ok
  end

  defp effect_deps_changed?(:__unset__, _deps), do: true
  defp effect_deps_changed?({_prev_deps, _}, :always), do: true
  defp effect_deps_changed?({prev_deps, _}, deps), do: prev_deps != deps
  defp effect_deps_changed?(_, _), do: true

  defp enqueue_effect(index, effect_fn, deps) do
    ctx = Process.get(:filament_render_context)
    effect_entry = {index, ctx.fiber_id, effect_fn, deps}

    # Declaration order; a child's effects sit where the child rendered.
    Process.put(:filament_render_context, %{ctx | pending_effects: [effect_entry | ctx.pending_effects]})
  end

  defp extract_cleanup({_prev_deps, cleanup}), do: cleanup
  defp extract_cleanup(_), do: nil

  @doc """
  Bind a reactive source once for the calling fiber and return a stable
  `%Filament.Source{}` struct.

  Accepts an existing source or a 0-arity factory fn that returns one.
  Parents bind the source once (e.g. via a session-keyed
  `ensure_started/1`) and pass the struct down to children that read
  their own projections via `use_value/2`.

      # Parent
      source = use_source(fn -> CartServer.cell(CartServer.ensure_started(session_id)) end)

      <Child source={source} />

      # Child
      count = use_value(source, fn
        :disconnected -> 0
        state         -> state.count
      end)

  A static HTTP render never calls the factory, since a factory may start a
  process that nothing would stop once the render is thrown away: it returns
  `nil`, and `use_value/2` gets `:disconnected`. A source passed directly is
  returned, so its current value appears in the initial HTML. With
  `static_subscribe: false`, `use_source/1` returns `nil` for either.

  On subsequent renders, reuses the cached handle if its underlying transport
  is still reachable; calls the factory again otherwise (e.g. the GenServer
  behind the source crashed).

  The struct exposes the underlying transport data via `source.data` for
  components that need to invoke server actions in event handlers:

      on_click={fn -> CartServer.add_item(source.data, item) end}

  See `Filament.Source` for the struct shape and `Filament.Cell` for the
  transport behaviour.

  Must be called at the top level of `render/1` in consistent order.
  """
  @spec use_source(Filament.Source.t() | (-> Filament.Source.t())) :: Filament.Source.t() | nil
  def use_source(source_or_fn) when is_function(source_or_fn, 0) or is_struct(source_or_fn, Filament.Source) do
    {slot_index, previous, ctx} = use_slot(:uninitialized)

    if skip_source?(ctx, source_or_fn) do
      commit_slot(slot_index, :uninitialized)
      nil
    else
      source = resolve_source_factory(source_or_fn, previous)
      commit_slot(slot_index, {:cell_resolved, source})
      source
    end
  end

  @doc """
  Bind a factory-backed source to an explicit identity.

  When `key` changes, calls the factory again even if the previous source is
  reachable. Use this for factories that close over a changing resource ID.
  Like `use_source/1`, a static HTTP render returns `nil` without calling the
  factory.
  """
  @spec use_source((-> Filament.Source.t()), term()) :: Filament.Source.t() | nil
  def use_source(factory_fn, key) when is_function(factory_fn, 0) do
    {slot_index, previous, ctx} = use_slot(:uninitialized)

    if skip_source?(ctx, factory_fn) do
      commit_slot(slot_index, :uninitialized)
      nil
    else
      source = resolve_source_factory(factory_fn, previous, key)
      commit_slot(slot_index, {:cell_resolved, source, key})
      source
    end
  end

  # A static render won't live, so it never calls a factory, which may start
  # a process nothing would stop; a ready source still reads its current value.
  defp skip_source?(%{sources: :subscribe}, _source_or_fn), do: false
  defp skip_source?(%{sources: :current}, %Filament.Source{}), do: false
  defp skip_source?(_ctx, _source_or_fn), do: true

  defp resolve_source_factory(factory_fn, {:cell_resolved, cached, key}, key) do
    if Filament.Cell.whereis(cached), do: cached, else: factory_fn.()
  end

  defp resolve_source_factory(factory_fn, _previous, _key), do: factory_fn.()

  defp resolve_source_factory(factory_fn, previous) when is_function(factory_fn, 0) do
    case previous do
      {:cell_resolved, %Filament.Source{} = cached} ->
        if Filament.Cell.whereis(cached), do: cached, else: factory_fn.()

      _ ->
        factory_fn.()
    end
  end

  defp resolve_source_factory(%Filament.Source{} = source, _previous), do: source

  @doc """
  Read a projected value from a source and subscribe to its updates.

  Generic over the source's transport — works against any module that implements
  `Filament.Cell` (the GenServer-backed observable, an in-process struct, a
  focus tracker, etc.). The component is unaware of how the source is fed.

  The hook subscribes with identity projection (the source delivers raw values)
  and applies the user-supplied `projection` at render time. A projection that
  closes over local component state always sees the current value.

  A static HTTP render reads the source's current value without subscribing.
  Returns `projection.(:disconnected)` when the source is `nil`, sources are
  disconnected, or the source can't reach its underlying state. An
  unreachable source is retried with backoff, and when the process behind a
  source exits (see `c:Filament.Cell.whereis/1`) the hook subscribes again,
  reaching a server restarted under the same name.

  ## Example

      defmodule Counter do
        use Filament.Observable.GenServer
        # ... handlers omitted ...
      end

      def render(%{counter: counter}) do
        source = Counter.cell(counter)

        count =
          use_value(source, fn
            :disconnected -> 0
            n -> n
          end)

        ~F"<p>{count}</p>"
      end

  `use_value/3` with `disconnected: value` returns `value` instead, and the
  projection sees only the source's values:

      count = use_value(source, & &1.count, disconnected: 0)

  Must be called at the top level of `render/1` in consistent order.
  """
  @spec use_value(Filament.Source.t() | nil, (term() | :disconnected -> term())) :: term()
  def use_value(cell, projection) when is_function(projection, 1) do
    {slot_index, previous, ctx} = use_slot(:uninitialized)
    cell = stand_in(cell, ctx.cells)

    if is_nil(cell) or ctx.sources != :subscribe do
      Filament.HookSlot.cleanup(previous)
      commit_slot(slot_index, :uninitialized)
      projection.(if cell && ctx.sources == :current, do: Filament.Cell.current(cell, & &1), else: :disconnected)
    else
      observable_subscribed(cell, projection, slot_index, previous, ctx)
    end
  end

  @doc "Like `use_value/2`, with `disconnected: value` returned for `:disconnected`."
  @spec use_value(Filament.Source.t() | nil, (term() -> term()), keyword()) :: term()
  def use_value(cell, projection, opts) when is_function(projection, 1) and is_list(opts) do
    case Keyword.validate!(opts, [:disconnected]) do
      [disconnected: value] ->
        use_value(cell, fn
          :disconnected -> value
          raw -> projection.(raw)
        end)

      [] ->
        use_value(cell, projection)
    end
  end

  # A test's stand-in replaces the server the source names, so the slot holds
  # the stub's source and every later subscribe, refresh and unsubscribe goes
  # to the stub. Calls made with the prop itself still reach the real server.
  defp stand_in(%Filament.Source{transport: Filament.Observable.GenServer, data: server} = cell, cells) do
    case cells do
      %{^server => stub} -> %{cell | data: stub}
      _ -> cell
    end
  end

  defp stand_in(cell, _cells), do: cell

  # The slot keeps this render's projection and value, so an update that
  # leaves the projected value unchanged can skip the next render.
  defp observable_subscribed(cell, projection, slot_index, previous, ctx) do
    subscription =
      case previous do
        {:cell_subscribed, ^cell, raw, subscriber, _projection, _value} ->
          {:ok, raw, subscriber}

        # A refresh keeps the subscription, and whatever the source holds for it.
        {:cell_resubscribe, ^cell, subscriber} ->
          observable_subscribe(cell, subscriber)

        # The retry timer owns the next attempt.
        {:cell_waiting, ^cell, _subscriber, _attempts} ->
          :waiting

        _ ->
          Filament.HookSlot.cleanup(previous)
          observable_subscribe(cell, {ctx.owner_pid, ctx.fiber_id, slot_index, monitor_source(cell)})
      end

    case subscription do
      :waiting ->
        commit_slot(slot_index, previous)
        projection.(:disconnected)

      {:ok, raw, subscriber} ->
        value = projection.(raw)
        commit_slot(slot_index, {:cell_subscribed, cell, raw, subscriber, projection, value})
        value

      # The timer owns the next attempt: a monitor that fires at once, on a
      # name not registered on a remote node, would skip the backoff.
      {:disconnected, {_owner, _fiber_id, _slot, ref} = subscriber} ->
        Process.demonitor(ref, [:flush])
        attempts = failed_attempts(previous, cell)
        retry_subscribe(ctx.owner_pid, subscriber, attempts)
        commit_slot(slot_index, {:cell_waiting, cell, subscriber, attempts + 1})
        projection.(:disconnected)
    end
  end

  defp failed_attempts({:cell_retry, cell, _subscriber, attempts}, cell), do: attempts
  defp failed_attempts(_previous, _cell), do: 0

  defp observable_subscribe(cell, subscriber) do
    case Filament.Cell.subscribe(cell, subscriber, &Function.identity/1) do
      {:ok, raw} -> {:ok, raw, subscriber}
      :disconnected -> {:disconnected, subscriber}
    end
  end

  # The subscriber's ref monitors the source's process, so the owner hears
  # `{:cell_resubscribe, ref, :process, pid, reason}` when it exits and
  # subscribes again, reaching a restarted server.
  defp monitor_source(cell) do
    case Filament.Cell.whereis(cell) do
      process when is_pid(process) or is_tuple(process) -> :erlang.monitor(:process, process, tag: :cell_resubscribe)
      _ -> make_ref()
    end
  end

  @retry_ms 100
  @max_retry_ms 5_000

  # Ask the owner to try again after a backoff, so a source that isn't
  # running yet, or is restarting, connects once it's up. The message has the
  # shape of the source's exit, so either finds the slot by its ref.
  defp retry_subscribe(owner, {_owner, _fiber_id, _slot, ref}, attempts) when is_pid(owner) do
    delay = min(@retry_ms * Integer.pow(2, min(attempts, 6)), @max_retry_ms)
    Process.send_after(owner, {:cell_resubscribe, ref, :process, nil, :retry}, delay)
  end

  defp retry_subscribe(_owner, _subscriber, _attempts), do: :ok

  # The LiveComponent the render is for, whose id its events target, or nil
  # in a LiveView.
  @doc false
  @spec event_target() :: non_neg_integer() | nil
  def event_target do
    case current_context() do
      %{event_target: target} -> target
      nil -> nil
    end
  end

  # An `on_*` attribute's value. Inside a LiveComponent it's a JS push with the
  # component as its target, so the event needs no `phx-target` of its own and
  # a LiveView's elements render exactly as they would without components.
  @doc false
  @spec event(function()) :: String.t()
  def event(handler) do
    event = "filament:" <> register_event_handler(handler)

    case event_target() do
      nil -> event
      target -> Phoenix.json_library().encode!([["push", %{event: event, target: target}]])
    end
  end

  @doc """
  Register a bubble or capture-phase event handler at the next slot.

  A handler takes no arguments or the event's params. The LiveView adapter
  also accepts `fn params, push -> ... end` for a bubble handler, which
  `Filament.Core.dispatch_event/4` doesn't run.

  A bubble handler returns the wire ref an element's `phx-*` attribute
  names. A capture handler runs for its descendants' events and has no ref
  of its own, so it returns `:ok`.
  """
  @spec register_event_handler(function()) :: String.t()
  @spec register_event_handler(function(), :bubble) :: String.t()
  @spec register_event_handler(function(), :capture) :: :ok
  def register_event_handler(handler, phase \\ :bubble)
      when (is_function(handler, 0) or is_function(handler, 1) or is_function(handler, 2)) and
             phase in [:bubble, :capture] do
    ctx =
      Process.get(:filament_render_context) ||
        raise ArgumentError, "hook called outside a render pass — hooks may only be called from render/1"

    fiber_id_str = to_string(ctx.fiber_id)
    {idx, new_ctx} = advance_handler_index(ctx, phase, handler)
    Process.put(:filament_render_context, new_ctx)
    if phase == :bubble, do: "#{fiber_id_str}:#{idx}", else: :ok
  end

  defp advance_handler_index(ctx, :bubble, handler) do
    idx = ctx.event_handler_index

    new_ctx = %{
      ctx
      | event_handler_index: idx + 1,
        new_event_handlers: Map.put(ctx.new_event_handlers, idx, handler)
    }

    {idx, new_ctx}
  end

  defp advance_handler_index(ctx, :capture, handler) do
    idx = ctx.capture_handler_index

    new_ctx = %{
      ctx
      | capture_handler_index: idx + 1,
        new_capture_handlers: Map.put(ctx.new_capture_handlers, idx, handler)
    }

    {idx, new_ctx}
  end
end
