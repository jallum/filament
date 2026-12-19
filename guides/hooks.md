# Hooks

Hooks are functions you call at the top level of `render/1` to access state,
subscribe to servers, and schedule side effects. Build application-facing,
domain-named hooks from `use_state`, `use_source`, `use_value`, and
`use_effect`. The Cart, Todo, Collaboration, and Inventory examples all
demonstrate this pattern.

## Rules of hooks

Three rules apply to every hook call, built-in or custom:

1. **Call at the top level of `render/1`** — not inside `if`, `case`, `for`,
   or any other conditional or loop.
2. **Call in consistent order** — hook identity is determined by call order
   (slot index). A hook that is called on some renders but not others corrupts
   all subsequent hooks in that component.
3. **Only call during a render pass** — hooks read and write a
   `RenderContext` stored in the process dictionary. Calling one outside
   `render/1` raises an `ArgumentError`.

These are the same rules as React hooks, for the same reason: stability of
slot identity across renders.

## use_state

```elixir
{value, setter} = use_state(initial)
```

Returns the current state value and a stable setter closure. On the first
render of a fiber, `value` is `initial`. On subsequent renders it is whatever
was last passed to `setter.(new_value)`. The setter sends a message to the
owning LiveView process, which re-renders only the affected fiber.

```elixir
def render(%{title: title}) do
  {filter, set_filter} = use_state(:all)

  ~F"""
  <footer>
    <button on_click={fn -> set_filter.(:all)    end}>All</button>
    <button on_click={fn -> set_filter.(:active) end}>Active</button>
    <button on_click={fn -> set_filter.(:done)   end}>Done</button>
  </footer>
  """
end
```

When the new value is built from the old one, pass the setter a function of
the current value. A handler sees the value of the render that made it, and a
second event can arrive before the first one's update is applied; a function
is applied to whatever the value is by then:

```elixir
<button on_click={fn -> set_count.(&(&1 + 1)) end}>+1</button>
```

A function passed to a setter is always applied, so to keep a function as the
state, wrap it: `set_callback.(fn _old -> callback end)`.

Setters are safe to capture in closures — the same function is reused across
renders so you can compare them with `==` if needed.

## Writing a domain hook with use_source and use_value

Components should usually call a domain hook such as `use_cart_count(cart)`.
Inside that hook, source binding and value projection are separate:

```elixir
source = use_source(source_or_factory_fn)
value  = use_value(source, fn
  :disconnected -> default_value
  state -> project(state)
end)
```

`use_source/1` binds a reactive source for the calling fiber and returns
a stable `%Filament.Source{}` struct. HTTP renders read each source's
current value without subscribing, but don't call factories: a factory's
`use_source/1` returns `nil` until the WebSocket connects. With
`static_subscribe: false` they don't read sources at all.

`use_value/2` subscribes this fiber's hook slot to the source and
returns the projected value. The projection function receives
`:disconnected` when the source is `nil`, unavailable, or subscriptions are disabled,
letting it return a safe default. `use_value/3` takes that default as an
option, so the projection sees only the source's values:

```elixir
value = use_value(source, &project/1, disconnected: default_value)
```

The argument to `use_source/1` is either:

- A `%Filament.Source{}` struct directly — typically built via the
  `cell/1` constructor that `use Filament.Observable.GenServer` injects
  (or `Filament.Source.new/2` for non-GenServer transports).
- A zero-arity factory function returning a `%Filament.Source{}` —
  called on the first connected render, and again on a later render of the
  same component if the underlying transport has died. Use this when the
  component owns the server's lifecycle.

A reader follows a server across a restart when its source names the server
(a registered name or a `{:via, ...}` tuple): `use_value/2` resubscribes to
whichever process holds the name. A source holding a pid goes stale when that
process exits. Call `use_value/2` in the component that calls `use_source/1`,
whose factory then runs again, or address the server by name.
- For a factory that closes over a changing resource ID, use
  `use_source(factory_fn, key)`. A changed key replaces the cached source
  even if the old transport remains reachable.

The struct exposes transport-specific data inside the hook. Domain hooks
can use the underlying server handle for subscriptions while companion
actions resolve the stable session ID for commands. Components handle neither
`Source` nor Registry details:

```elixir
# In CartWeb.Hooks
def use_cart(session_id) do
  case use_source(fn -> Cart.Server.cell(Cart.Server.ensure_started(session_id)) end, session_id) do
    nil -> nil
    source -> source.data
  end
end

def use_cart_count(session_id) do
  cart = use_cart(session_id)
  source = if cart, do: Filament.Observable.GenServer.cell(cart)
  use_value(source, fn
    :disconnected -> 0
    state -> Cart.State.item_count(state)
  end)
end

def add_item(session_id, item) do
  Cart.Server.add_item(Cart.Server.via_registry(session_id), item)
end

# In components
count = use_cart_count(session_id)
on_click={fn -> CartWeb.Hooks.add_item(session_id, item) end}

# Component owns the server lifecycle; the default constructor wraps any
# server reference
source = use_source(fn ->
  {:ok, pid} = Todo.Store.start_link([])
  Todo.Store.cell(pid)
end)

todos = use_value(source, fn
  :disconnected -> []
  s -> s
end)

# Multiple projections can live in separate domain hooks.
```

Passing `session_id` as a prop lets each child apply its own domain hook
without repeating the factory code or touching transport internals. The
supervised `ensure_started` lookup is idempotent, so the hooks agree on one cart.
Both factories run only once the view is live: a static render starts neither
the session's cart nor the todo store.

### Projection runs client-side and can close over local state

The projection function is evaluated on the client (in the component's render
pass), not on the server. This means it can close over any local variables that
are in scope at the call site — including `use_state` values — and those
captures are always current because the projection re-runs on every render.

```elixir
{filter, set_filter} = use_state(:all)

filtered = use_value(store, fn
  :disconnected -> []
  items -> Enum.filter(items, &matches?(&1, filter))
end)
```

Whenever `filter` changes (via `set_filter`), the component re-renders and the
projection immediately applies the new filter to the latest raw state from the
server — no need to involve the server in the filtering logic.

The server applies change-or-bust on the **raw state**: it sends an update only
when `new_raw_state !== last_raw_state`. The projection is then applied
client-side each render to derive the value the component actually uses.

### handle_current/1 and handle_subscribe/2

An observable server publishes its whole state by default. Implement
`handle_current/1` to publish something else; subscribes, `Cell.current/2`
and refreshes all read it:

```elixir
@impl Filament.Observable
def handle_current(state), do: {:ok, state.items, state}
```

Implement `handle_subscribe/2` only to track subscribers, returning
`{:ok, new_state}`, or to reject them with `{:error, reason, new_state}`. The
value a subscriber starts from is always `handle_current/1`'s.

See the [Observables guide](observables.html) for the change-or-bust mechanism
and projection patterns.

## When a component renders

A component renders only when one of its inputs changes:

- its props (`!==` against the props it last rendered with),
- a `use_state` value (setting the value it already holds does nothing), or
- a value it reads with `use_value` (compared after projection).

Nothing else triggers a render. When a parent renders, each child whose
props are unchanged keeps its last output, along with its whole subtree.
When a child's state changes, only that child renders; its ancestors keep
their output.

Closures in props compare by value: two closures from the same `fn` in the
source, capturing equal values, are `===`. A parent that rebuilds
`on_pick={fn -> set_picked.(item.id) end}` on every render does not
re-render the child unless `item.id` changed. A closure capturing something
created on each render, such as `make_ref()`, makes the child render every
time.

Anything a component reads *while rendering* must come from one of these
inputs. A function prop called during render (a render prop) that reads
ETS, the process dictionary or a GenServer is still `===` after that data
changes, so the child keeps stale output. Pass the data itself, or read it
with `use_value`. Event handlers are not affected: they run when the event
fires and read current data then.

## use_effect

```elixir
use_effect(fn -> cleanup_fn_or_nil end, deps)
```

Schedules a zero-arity function to run after the render completes. The
function may return a zero-arity cleanup function that is called before the
effect re-runs (when deps change) or when the fiber unmounts.

`deps` controls re-execution:

- `[]` — run once on mount, cleanup on unmount.
- `[dep1, dep2, ...]` — re-run whenever any dep changes (`Kernel.==`
  comparison); cleanup before re-run.
- `:always` — run on every render.

```elixir
use_effect(fn ->
  ref = Phoenix.PubSub.subscribe(MyApp.PubSub, "topic:#{id}")
  fn -> Phoenix.PubSub.unsubscribe(MyApp.PubSub, "topic:#{id}") end
end, [id])
```

A static (HTTP) render runs no effects; the connected render does.

## use_navigate

```elixir
navigate = use_navigate()
navigate.(patch: "/?page=2")
```

Returns a function that asks the page to change its URL. It takes the
options Phoenix's `<.link>` does:

- `patch: path` — the URL changes and the LiveView stays
  (`push_patch`); its `handle_params/3` hears the new URL.
- `navigate: path` — another LiveView in the same `live_session`
  (`push_navigate`).
- `href: url` — a full page load (`redirect`); a URL not starting with
  `/` is external.
- `replace: true` — with `patch:` or `navigate:`, replaces the current
  history entry instead of adding one.

Call it from an event handler or an effect, never during render. It sends
the page a message, so the navigation happens once the current event is
done. `Filament.LiveView` applies it; no `handle_info/2` of your own is
needed.

The URL comes back to components as props: the view's `handle_params/3`
puts what they need with `Filament.LiveView.put_props/2`. A page that keeps
its state both in a process and in the URL can tell the echo of its own
patch from the browser's Back, Forward or a link with
`Filament.LiveView.own_patch?/1`:

```elixir
def handle_params(params, _uri, socket) do
  own = Filament.LiveView.own_patch?(socket)
  {:noreply, Filament.LiveView.put_props(socket, chips: params["c"], own_patch: own)}
end
```

In a `Filament.LiveComponent`, the navigation arrives at the host
LiveView, which applies it with `Filament.LiveView.navigate/2`; see
`Filament.LiveComponent`.

A link needs no handler. In `~F`, `navigate` and `patch` on an `<a>` are
`<.link>`'s, and `replace` goes with either:

```elixir
~F"""
<a navigate={~p"/vendors"}>Vendors</a>
<a patch={"/?page=#{page + 1}"} replace>Next</a>
"""
```

They render the `href` and the attributes LiveView's client follows over
the socket, so a click navigates without a round trip through the
component. Only the `href` is dynamic, as with `<.link>`, so a list of
links sends each row's path and nothing more.

## use_head

```elixir
use_head(
  title: "#{product.name} · brasscheck.bot",
  canonical: url(~p"/products/#{product.slug}"),
  meta: [description: product.summary, "og:title": product.name]
)
```

Declares the document's head: its title, canonical URL and meta tags. Each
component declares what it knows. A layout declares the site's title and
description, and a page declares its own. The deepest declaration of each
wins, and among siblings the last one wins. A `nil` declares nothing, so
the value above it stays. A meta name that begins `og:` is rendered as an
Open Graph `property`; any other is rendered as a `name`.

`Filament.LiveView` puts the title in the `page_title` assign. The root
layout renders it with `<.live_title>`, and the rest with
`Filament.LiveView.head_tags/1`:

```heex
<head>
  <.live_title default="brasscheck.bot">{assigns[:page_title]}</.live_title>
  <Filament.LiveView.head_tags head={assigns[:filament_head]} />
  ...
</head>
```

LiveView never renders the root layout again after the first page load.
LiveView itself keeps the title current. Filament's runtime script
replaces the canonical link and the meta tags as the components change
them and when a live navigation reaches another `Filament.LiveView`. A view
that assigns `page_title` in its own `mount/3` keeps that title.

A component in a `Filament.LiveComponent` declares nothing, because the
LiveView that hosts it owns the head. In tests, `Filament.Test.declared_head/1`
returns what a view declares.

## Composing hooks into custom hooks

Any module function that calls `use_state`, `use_value`, or `use_effect`
is a custom hook. The only requirements are that it is called at the top level
of `render/1` and always calls the same hooks in the same order.

Custom hooks let you extract domain behaviour that would otherwise clutter
`render/1` and repeat across components.

### Example: use_hold (inventory example)

The inventory example (`examples/inventory/lib/inventory_web/hooks.ex`)
defines `use_hold/3` — a hook that manages quantity-based resource holds
against an `Inventory.Server`. It composes `use_value` and `use_state`
and returns a tuple of the held quantity, current item state, and
`hold`/`release` closures:

```elixir
defmodule InventoryWeb.Hooks do
  import Filament.Hooks

  def use_hold(server, item_id, opts \\ []) do
    disconnected_val = Keyword.get(opts, :disconnected, :disconnected)
    sentinel = :__hold_disconnected__

    source = use_source(Inventory.Server.cell(server))

    item =
      use_value(source, fn
        :disconnected -> sentinel
        state -> Map.get(state, item_id)
      end)

    {held_qty, set_held_qty} = use_state(0)

    if item == sentinel do
      disconnected_val
    else
      holder = use_identity()

      hold = fn qty ->
        case GenServer.call(server, {:filament_hold, item_id, qty, holder}) do
          :ok -> set_held_qty.(&(&1 + qty))
          {:error, reason} -> raise "hold denied for #{inspect(item_id)}: #{inspect(reason)}"
        end
      end

      release = fn qty ->
        GenServer.cast(server, {:filament_release_qty, item_id, qty, holder})
        set_held_qty.(&max(0, &1 - qty))
      end

      {held_qty, item, hold, release}
    end
  end
end
```

Key points about this implementation:

- **`use_source/1` + `use_value/2`** — resolves the server, then
  projects to a single item, so only updates to `item_id` trigger a re-render
  of this fiber.
- **`use_state`** — tracks held quantity locally; the server is the source of
  truth for availability but the component tracks its own portion of the hold.
- **`:disconnected` sentinel** — a private atom distinct from `nil` or `false`
  lets the hook distinguish "not yet connected" from "item not found", and
  return the caller's `disconnected:` value cleanly.
- **`use_identity/0`** — `{owner_pid, fiber_id}` for this component, used as
  the hold owner. The subscriber term `handle_unsubscribe/2` receives starts
  with the same pair, so the server releases a component's holds when it
  unmounts or its LiveView goes away.

The hook is used from `InventoryItem` by importing the hooks module and
calling it at the top of `render/1`:

```elixir
defmodule InventoryWeb.Components.InventoryItem do
  use Filament.Component
  import InventoryWeb.Hooks

  defcomponent do
    prop(:item_id, :string, required: true)
    prop(:server, :any, required: true)

    def render(%{item_id: item_id, server: server}) do
      noop = fn _ -> :ok end

      {held_qty, item, hold, release} =
        use_hold(server, item_id, disconnected: {0, nil, noop, noop})

      ~F"""
      <div class="inventory-item">
        {if item do}
          <strong>{item.name}</strong>
          <span class="available">{item.available} available</span>
          {if held_qty > 0 do}
            <span class="held">Holding: {held_qty}</span>
            <button on_click={fn -> release.(1) end}>−</button>
          {end}
          {if item.available > 0 do}
            <button on_click={fn -> hold.(1) end}>+</button>
          {else}
            <span class="status out-of-stock">Out of Stock</span>
          {end}
        {end}
      </div>
      """
    end
  end
end
```

### Automatic release on disconnect

The hold release on disconnect is handled entirely in the server's
`handle_unsubscribe/2` callback, which `Observable.GenServer` calls when a
subscriber's component unmounts or its LiveView process terminates. This means the hook itself does not
need to set up an `on_unmount` callback or `use_effect` for cleanup — the
server owns that contract:

```elixir
@impl Filament.Observable
def handle_unsubscribe(subscriber, state) do
  # subscriber is {owner_pid, fiber_id, slot_index, generation}
  {pid, fiber_id, _slot, _generation} = subscriber

  case Map.pop(state.holds, {pid, fiber_id}) do
    {nil, _} ->
      {:ok, state}

    {holder_holds, new_holds} ->
      new_items =
        Enum.reduce(holder_holds, state.items, fn {item_id, qty}, acc ->
          Map.update(acc, item_id, nil, &%{&1 | available: &1.available + qty})
        end)

      new_state = %{state | items: new_items, holds: new_holds}
      notify_observers(new_state.items)
      {:ok, new_state}
  end
end
```

## Writing your own custom hooks

The pattern generalises to any domain concept that combines state and
subscriptions:

1. Create a module (or add to an existing one) and `import Filament.Hooks`.
2. Write a function that calls one or more of `use_state`, `use_value`,
   and `use_effect` unconditionally at its top level.
3. Return whatever tuple or value the caller needs.
4. Import and call it at the top level of `render/1` in your components.

Because hook slot identity is component-local, two components using the same
custom hook each get independent slot storage — there is no shared state
between them.

## Transport-agnostic subscription

`use_value/2` accepts any `%Filament.Source{}` regardless of which
transport backs it. The struct carries a `transport` module that
implements the `Filament.Cell` behaviour and the `data` the transport
needs (a pid, an Agent ref, a struct — whatever).

The `Filament.Observable.GenServer` transport ships with Filament;
non-GenServer transports (in-process structs, focus trackers, custom
backends) can be added without changing the hook.

```elixir
def render(_assigns) do
  source = MyApp.AgentCell.cell(agent_pid)
  # or: Filament.Source.new(MyApp.AgentCell, agent_pid)

  count = use_value(source, fn
    :disconnected -> 0
    state -> state.count
  end)

  ~F"<span>{count}</span>"
end
```

See the **[Cells guide](cells.html)** for the transport authoring
contract.

## API reference

See `Filament.Hooks` for the full `@spec` signatures of `use_state/1`,
`use_source/1`, `use_value/2`, `use_effect/2`, `use_navigate/0` and `use_head/1`.
