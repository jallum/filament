defmodule Filament.TagEngine do
  @moduledoc false

  @behaviour EEx.Engine

  # Directly inside a component tag's body, where slot entries go. As in
  # HEEx: an entry inside a block or an element would be hoisted out of it;
  # `:if` and `:for` on the entry place it conditionally.
  alias Phoenix.Component.MacroComponent
  alias Phoenix.LiveView.TagEngine.Tokenizer
  alias Phoenix.LiveView.TagEngine.Tokenizer.ParseError

  defguardp is_slot_entry_position(state)
            when state.slots != [] and elem(hd(state.tags), 0) == :remote_component and
                   elem(hd(state.stack), 0) == :substate

  # The props of the render a template runs in, for its slot render sites.
  @props_var Macro.var(:filament_props, __MODULE__)

  @doc """
  Compiles the given string into Elixir AST.

  The accepted options are:

    * `tag_handler` - Required. The module implementing the `Phoenix.LiveView.TagEngine` behavior.
    * `caller` - Required. The `Macro.Env`.
    * `line` - the starting line offset. Defaults to 1.
    * `file` - the file of the template. Defaults to `"nofile"`.
    * `indentation` - the indentation of the template. Defaults to 0.

  """
  def compile(source, options) do
    options =
      options
      |> Keyword.validate!([
        :caller,
        :tag_handler,
        line: 1,
        indentation: 0,
        file: "nofile"
      ])
      |> Keyword.merge(
        engine: Filament.TagEngine,
        source: source
      )

    EEx.compile_string(source, options)
  end

  @doc """
  Classify the tag type from the given binary.

  This must return a tuple containing the type of the tag and the name of tag.
  For instance, for LiveView which uses HTML as default tag handler this would
  return `{:tag, 'div'}` in case the given binary is identified as HTML tag.

  You can also return `{:error, "reason"}` so that the compiler will display this
  error.
  """
  @callback classify_type(name :: binary()) :: {type :: atom(), name :: binary()}

  @doc """
  Returns if the given tag name is void or not.

  That's mainly useful for HTML tags and used internally by the compiler. You
  can just implement as `def void?(_), do: false` if you want to ignore this.
  """
  @callback void?(name :: binary()) :: boolean()

  @impl true
  def init(opts) do
    tag_handler = Keyword.fetch!(opts, :tag_handler)

    # `Filament.VNodeEngine` is the only supported subengine. It receives
    # structured tag-open/close events from `handle_tag/3` rather than
    # HTML markup interleaved into `handle_text`.
    subengine = Filament.VNodeEngine

    %{
      cont: {:text, :enabled},
      tokens: [],
      subengine: subengine,
      substate: subengine.init(opts),
      file: Keyword.get(opts, :file, "nofile"),
      indentation: Keyword.get(opts, :indentation, 0),
      caller: Keyword.fetch!(opts, :caller),
      source: Keyword.fetch!(opts, :source),
      tag_handler: tag_handler
    }
  end

  # Phoenix LiveView 1.2.17 gave the tokenizer's finalize the function HEEx
  # trims leading text with.
  if Code.ensure_loaded?(Tokenizer) and function_exported?(Tokenizer, :finalize, 5) do
    defp finalize(tokens, file, cont, source),
      do: Tokenizer.finalize(tokens, file, cont, source, &String.trim_leading/1)
  else
    defp finalize(tokens, file, cont, source), do: Tokenizer.finalize(tokens, file, cont, source)
  end

  ## These callbacks return AST

  @impl true
  def handle_body(state) do
    %{tokens: tokens, file: file, cont: cont, source: source} = state
    tokens = finalize(tokens, file, cont, source)

    token_state =
      state
      |> token_state()
      |> continue(tokens)
      |> validate_unclosed_tags!("template")

    ast = invoke_subengine(token_state, :handle_body, [])

    if token_state.render_sites? do
      quote do
        unquote(@props_var) = Filament.Renderer.current_props()
        unquote(ast)
      end
    else
      ast
    end
  end

  defp validate_unclosed_tags!(%{tags: [tag | _]} = state, context) do
    {_type, _name, _attrs, meta} = tag
    message = "end of #{context} reached without closing tag for <#{meta.tag_name}>"
    raise_syntax_error!(message, meta, state)
  end

  defp validate_unclosed_tags!(%{stack: stack} = state, context) do
    case Enum.find(stack, &match?({:jsx_block, _, _, _}, &1)) do
      {:jsx_block, kind, _ast, meta} ->
        raise_syntax_error!(
          "end of #{context} reached without closing {end} for {#{kind}}",
          meta,
          state
        )

      nil ->
        state
    end
  end

  @impl true
  def handle_end(state) do
    state
    |> token_state()
    |> continue(Enum.reverse(state.tokens))
    |> validate_unclosed_tags!("do-block")
    |> invoke_subengine(:handle_end, [])
  end

  defp token_state(%{
         subengine: subengine,
         substate: substate,
         file: file,
         caller: caller,
         source: source,
         indentation: indentation,
         tag_handler: tag_handler
       }) do
    %{
      subengine: subengine,
      substate: substate,
      source: source,
      file: file,
      stack: [],
      tags: [],
      slots: [],
      render_sites?: false,
      caller: caller,
      indentation: indentation,
      tag_handler: tag_handler
    }
  end

  defp continue(token_state, tokens) do
    handle_token(tokens, token_state)
  end

  ## These callbacks update the state

  @impl true
  def handle_begin(state) do
    update_subengine(%{state | tokens: []}, :handle_begin, [])
  end

  @impl true
  def handle_text(state, meta, text) do
    %{file: file, indentation: indentation, tokens: tokens, cont: cont, source: source} = state
    tokenizer_state = Tokenizer.init(indentation, file, source, state.tag_handler)
    {tokens, cont} = Tokenizer.tokenize(text, meta, tokens, cont, tokenizer_state)

    %{
      state
      | tokens: tokens,
        cont: cont,
        source: state.source
    }
  end

  @impl true
  def handle_expr(%{tokens: tokens} = state, marker, expr) do
    %{state | tokens: [{:expr, marker, expr} | tokens]}
  end

  ## Helpers

  defp push_substate_to_stack(%{substate: substate, stack: stack} = state) do
    %{state | stack: [{:substate, substate} | stack]}
  end

  defp pop_substate_from_stack(%{stack: [{:substate, substate} | stack]} = state) do
    %{state | stack: stack, substate: substate}
  end

  defp push_stack_item(%{stack: stack} = state, item), do: %{state | stack: [item | stack]}

  defp pop_stack_item(%{stack: [_ | stack]} = state), do: %{state | stack: stack}

  defp classify_body_expr(value, _meta, opts) do
    trimmed = String.trim(value)

    cond do
      trimmed == "else" -> :jsx_else
      trimmed == "end" -> :jsx_end
      block_opener?(trimmed) -> parse_block_opener(trimmed, opts)
      clause_expr?(trimmed, opts) -> {:jsx_clause, trimmed}
      true -> :expr
    end
  end

  defp block_opener?(trimmed) do
    (String.starts_with?(trimmed, "if ") or String.starts_with?(trimmed, "for ") or
       String.starts_with?(trimmed, "case ") or String.starts_with?(trimmed, "cond ")) and
      String.ends_with?(trimmed, " do")
  end

  defp parse_block_opener(trimmed, opts) do
    placeholder =
      if String.starts_with?(trimmed, "case ") or String.starts_with?(trimmed, "cond "),
        do: "\ntrue -> nil\nend",
        else: "\nnil\nend"

    case Code.string_to_quoted(trimmed <> placeholder, opts) do
      {:ok, {:if, _, [cond_ast, [do: nil]]}} ->
        {:if_block, cond_ast}

      {:ok, {:for, _, for_args}} ->
        {gen_args, _} = Enum.split(for_args, length(for_args) - 1)
        {:for_block, gen_args}

      {:ok, {:case, _, [subject, [do: [_]]]}} ->
        {:case_block, subject}

      {:ok, {:cond, _, [[do: [_]]]}} ->
        {:cond_block, nil}

      _ ->
        :expr
    end
  end

  defp jsx_else(%{stack: [{:jsx_block, :if, _expr, _block_meta} | _]} = state, _else_meta, tokens) do
    then_body = invoke_subengine(state, :handle_end, [])

    state
    |> push_stack_item({:jsx_else, then_body})
    |> update_subengine(:handle_begin, [])
    |> continue(tokens)
  end

  defp jsx_else(state, else_meta, _tokens) do
    raise_syntax_error!("{else} without matching {if}", else_meta, state)
  end

  defp clause_expr?(value, opts) do
    String.ends_with?(value, "->") or
      (String.contains?(value, "->") and
         match?(
           {:ok, {:case, _, [_, [do: [{:->, _, _}]]]}},
           Code.string_to_quoted("case nil do\n" <> value <> "\nend", opts)
         ))
  end

  defp jsx_clause(%{stack: [{:jsx_block, kind, _, _} | _]} = state, clause, meta, opts, tokens)
       when kind in [:case, :cond] do
    _before_first_clause = invoke_subengine(state, :handle_end, [])
    {patterns, inline} = parse_clause!(kind, clause, meta, opts, state)

    state
    |> push_stack_item({:jsx_clause, patterns, [], meta})
    |> update_subengine(:handle_begin, [])
    |> emit_inline_clause(inline)
    |> continue(tokens)
  end

  defp jsx_clause(
         %{stack: [{:jsx_clause, patterns, clauses, clause_meta}, {:jsx_block, kind, _, _} | _]} = state,
         clause,
         meta,
         opts,
         tokens
       )
       when kind in [:case, :cond] do
    body = invoke_subengine(state, :handle_end, [])
    completed = {:->, [line: clause_meta.line], [patterns, body]}
    {next_patterns, inline} = parse_clause!(kind, clause, meta, opts, state)

    state
    |> pop_stack_item()
    |> push_stack_item({:jsx_clause, next_patterns, [completed | clauses], meta})
    |> update_subengine(:handle_begin, [])
    |> emit_inline_clause(inline)
    |> continue(tokens)
  end

  defp jsx_clause(state, _clause, meta, _opts, _tokens) do
    raise_syntax_error!("clause without matching {case ... do} or {cond do}", meta, state)
  end

  defp parse_clause!(kind, clause, meta, opts, state) do
    inline? = not String.ends_with?(String.trim(clause), "->")
    opener = if kind == :case, do: "case nil do\n", else: "cond do\n"
    body = if inline?, do: clause, else: clause <> " nil"

    case Code.string_to_quoted(opener <> body <> "\nend", opts) do
      {:ok, {^kind, _, args}} ->
        case List.last(args) do
          [do: [{:->, _, [patterns, expression]}]] -> {patterns, if(inline?, do: {:inline, expression})}
          _ -> raise_syntax_error!("invalid #{kind} clause", meta, state)
        end

      _ ->
        raise_syntax_error!("invalid #{kind} clause", meta, state)
    end
  end

  defp emit_inline_clause(state, nil), do: state
  defp emit_inline_clause(state, {:inline, expression}), do: update_subengine(state, :handle_expr, ["=", expression])

  defp jsx_end(
         %{stack: [{:jsx_clause, patterns, clauses, clause_meta}, {:jsx_block, kind, subject, _} | _]} = state,
         tokens
       )
       when kind in [:case, :cond] do
    body = invoke_subengine(state, :handle_end, [])
    clauses = Enum.reverse([{:->, [line: clause_meta.line], [patterns, body]} | clauses])
    args = if kind == :case, do: [subject, [do: clauses]], else: [[do: clauses]]
    ast = {kind, [], args}

    state
    |> pop_stack_item()
    |> pop_stack_item()
    |> pop_substate_from_stack()
    |> update_subengine(:handle_expr, ["=", ast])
    |> continue(tokens)
  end

  defp jsx_end(%{stack: [{:jsx_block, kind, _, meta} | _]} = state, _tokens) when kind in [:case, :cond] do
    raise_syntax_error!("{#{kind}#{if kind == :case, do: " ..."} do} requires at least one clause", meta, state)
  end

  defp jsx_end(%{stack: [{:jsx_else, then_body}, {:jsx_block, :if, cond_ast, _bm} | _]} = state, tokens) do
    else_body = invoke_subengine(state, :handle_end, [])

    ast =
      quote do
        if unquote(cond_ast), do: unquote(then_body), else: unquote(else_body)
      end

    state
    |> pop_stack_item()
    |> pop_stack_item()
    |> pop_substate_from_stack()
    |> update_subengine(:handle_expr, ["=", ast])
    |> continue(tokens)
  end

  defp jsx_end(%{stack: [{:jsx_block, :if, cond_ast, _bm} | _]} = state, tokens) do
    body = invoke_subengine(state, :handle_end, [])

    ast =
      quote do
        if unquote(cond_ast), do: unquote(body)
      end

    state
    |> pop_stack_item()
    |> pop_substate_from_stack()
    |> update_subengine(:handle_expr, ["=", ast])
    |> continue(tokens)
  end

  defp jsx_end(%{stack: [{:jsx_block, :for, for_args, _bm} | _]} = state, tokens) do
    body = invoke_subengine(state, :handle_end, [])
    for_ast = {:for, [], for_args ++ [[do: body]]}

    # The `for` expression produces a list; the surrounding vnode tree
    # expects a single child node. Wrap as `{:fragment, list}` so the
    # substrate walker descends into the iteration results in order.
    ast = {:fragment, for_ast}

    state
    |> pop_stack_item()
    |> pop_substate_from_stack()
    |> update_subengine(:handle_expr, ["=", ast])
    |> continue(tokens)
  end

  # A block's branches each build their own vnodes, so every tag opened in one
  # must close in it, and a tag can't close one opened outside the block.
  defp close_block_tags!(state, meta, token) do
    case innermost_block(state) do
      nil when token == "{end}" ->
        raise_syntax_error!("{end} without matching {if}, {for}, {case}, or {cond}", meta, state)

      {:jsx_block, kind, _, %{tag_depth: depth}} when length(state.tags) > depth ->
        [{_type, name, _attrs, tag_meta} | _] = state.tags

        raise_syntax_error!(
          "<#{name}> at line #{tag_meta.line} must be closed before #{token} of its {#{kind}}",
          meta,
          state
        )

      _ ->
        state
    end
  end

  defp innermost_block(state), do: Enum.find(state.stack, &match?({:jsx_block, _, _, _}, &1))

  defp invoke_subengine(%{subengine: subengine, substate: substate}, fun, args) do
    apply(subengine, fun, [substate | args])
  end

  defp update_subengine(state, fun, args) do
    %{state | substate: invoke_subengine(state, fun, args)}
  end

  defp maybe_prune_text_after_macro_component("", tokens), do: prune_text(tokens)
  defp maybe_prune_text_after_macro_component(_ast, tokens), do: tokens

  defp prune_text([{:text, text, meta} | tokens]), do: [{:text, String.trim_leading(text), meta} | tokens]
  defp prune_text(tokens), do: tokens

  defp push_tag(state, token) do
    %{state | tags: [token | state.tags]}
  end

  defp pop_tag!(%{tags: [{type, tag_name, _attrs, _meta} = tag | tags]} = state, {:close, type, tag_name, close_meta}) do
    case innermost_block(state) do
      {:jsx_block, kind, _, %{tag_depth: depth} = block_meta} when length(tags) < depth ->
        message = "</#{tag_name}> closes a tag opened outside the {#{kind}} at line #{block_meta.line}"
        raise_syntax_error!(message, close_meta, state)

      _ ->
        {tag, %{state | tags: tags}}
    end
  end

  defp pop_tag!(
         %{tags: [{type, tag_open_name, _attrs, tag_open_meta} | _]} = state,
         {:close, type, tag_close_name, tag_close_meta}
       ) do
    hint = closing_void_hint(tag_close_name, state)

    message = """
    unmatched closing tag. Expected </#{tag_open_name}> for <#{tag_open_name}> \
    at line #{tag_open_meta.line}, got: </#{tag_close_name}>#{hint}\
    """

    raise_syntax_error!(message, tag_close_meta, state)
  end

  defp pop_tag!(state, {:close, _type, tag_name, tag_meta}) do
    hint = closing_void_hint(tag_name, state)
    message = "missing opening tag for </#{tag_name}>#{hint}"
    raise_syntax_error!(message, tag_meta, state)
  end

  defp closing_void_hint(tag_name, state) do
    if state.tag_handler.void?(tag_name) do
      " (note <#{tag_name}> is a void tag and cannot have any content)"
    else
      ""
    end
  end

  ## handle_token

  # Expr

  defp handle_token([{:expr, marker, expr} | tokens], state) do
    state
    |> update_subengine(:handle_expr, [marker, expr])
    |> continue(tokens)
  end

  defp handle_token([{:body_expr, value, %{line: line, column: column} = meta} | tokens], state) do
    opts = [line: line, column: column, file: state.file]

    case classify_body_expr(value, meta, opts) do
      {:if_block, cond_ast} ->
        state
        |> push_substate_to_stack()
        |> push_stack_item({:jsx_block, :if, cond_ast, Map.put(meta, :tag_depth, length(state.tags))})
        |> update_subengine(:handle_begin, [])
        |> continue(tokens)

      {:for_block, for_args} ->
        state
        |> push_substate_to_stack()
        |> push_stack_item({:jsx_block, :for, for_args, Map.put(meta, :tag_depth, length(state.tags))})
        |> update_subengine(:handle_begin, [])
        |> continue(tokens)

      {:case_block, subject} ->
        state
        |> push_substate_to_stack()
        |> push_stack_item({:jsx_block, :case, subject, Map.put(meta, :tag_depth, length(state.tags))})
        |> update_subengine(:handle_begin, [])
        |> continue(tokens)

      {:cond_block, nil} ->
        state
        |> push_substate_to_stack()
        |> push_stack_item({:jsx_block, :cond, nil, Map.put(meta, :tag_depth, length(state.tags))})
        |> update_subengine(:handle_begin, [])
        |> continue(tokens)

      {:jsx_clause, clause} ->
        state |> close_block_tags!(meta, "clause") |> jsx_clause(clause, meta, opts, tokens)

      :jsx_else ->
        state |> close_block_tags!(meta, "{else}") |> jsx_else(meta, tokens)

      :jsx_end ->
        state |> close_block_tags!(meta, "{end}") |> jsx_end(tokens)

      :expr ->
        quoted = Code.string_to_quoted!(value, opts)

        state
        |> update_subengine(:handle_expr, ["=", quoted])
        |> continue(tokens)
    end
  end

  # Text

  defp handle_token([{:text, text, %{line_end: line, column_end: column}} | tokens], state) do
    if text == "" do
      continue(state, tokens)
    else
      state
      |> update_subengine(:handle_text, [[line: line, column: column], text])
      |> continue(tokens)
    end
  end

  # Remote function component (self close)

  defp handle_token([{:remote_component, name, attrs, %{closing: :self} = tag_meta} | tokens], state) do
    attrs = postprocess_attrs(attrs, state)
    {mod_ast, _mod_size, fun} = decompose_remote_component_tag!(name, tag_meta, state)
    line = tag_meta.line

    {assigns, attr_info} =
      build_self_close_component_assigns({"remote component", name}, attrs, tag_meta.line, state)

    mod = expand_with_line(mod_ast, line, state.caller)
    store_component_call({mod, fun}, attr_info, [], line, state)

    ast =
      case pop_special_attrs!(attrs, tag_meta, state) do
        {false, _tag_meta, _attrs} ->
          build_filament_component_ast(state, mod_ast, fun, assigns, nil, line)

        {true, new_meta, _new_attrs} ->
          build_self_close_component_with_special(new_meta, fn key_ast ->
            build_filament_component_ast(state, mod_ast, fun, assigns, key_ast, line)
          end)
      end

    emit_self_close_component(state, ast, tokens)
  end

  # Remote function component (with inner content). Named slots are captured
  # by their own substates; any other inline markup becomes the `children` prop.

  defp handle_token([{:remote_component, name, attrs, tag_meta} | tokens], state) do
    attrs = postprocess_attrs(attrs, state)
    {mod_ast, _mod_size, fun} = decompose_remote_component_tag!(name, tag_meta, state)

    {regular_assigns, _attr_info} =
      build_self_close_component_assigns({"remote component", name}, attrs, tag_meta.line, state)

    {has_special?, special, _attrs} = pop_special_attrs!(attrs, tag_meta, state)

    state
    |> push_tag({:remote_component, name, {mod_ast, fun, regular_assigns, has_special?, special}, tag_meta})
    |> push_slots_frame()
    |> push_substate_to_stack()
    |> update_subengine(:handle_begin, [])
    |> continue(tokens)
  end

  # Self-closing `<:slot_name />` directly inside a component tag: an entry
  # with no content, as in HEEx.

  defp handle_token([{:slot, slot_name, attrs, %{closing: :self} = tag_meta} | tokens], state)
       when state.slots != [] and elem(hd(state.tags), 0) == :remote_component and elem(hd(state.stack), 0) == :substate do
    {slot_atom, slot_attrs_ast, has_special?, special} = parse_slot_entry(slot_name, attrs, tag_meta, state)
    entry_ast = build_slot_entry_ast({:fragment, []}, slot_attrs_ast, has_special?, special)

    state
    |> add_slot_entry(slot_atom, entry_ast)
    |> continue(tokens)
  end

  # Provider render site: <:slot_name /> inside a component's own render/1
  # template. It reads the props the template's render received, bound when
  # the template starts: a site inside a slot entry's content renders during
  # another component's render.

  defp handle_token([{:slot, slot_name, attrs, %{closing: :self} = tag_meta} | tokens], state) do
    slot_atom = String.to_atom(slot_name)
    default_ast = parse_slot_default(attrs, state) || declared_slot_default(state.caller, slot_atom)

    vnode_ast =
      quote line: tag_meta.line do
        {:slot, unquote(slot_atom), Map.get(unquote(@props_var), unquote(slot_atom), []), unquote(default_ast)}
      end

    %{state | render_sites?: true}
    |> update_subengine(:handle_expr, ["=", vnode_ast])
    |> continue(tokens)
  end

  # Slot sub-tag consumer: <:slot_name>...</:slot_name> inside a component tag

  defp handle_token([{:slot, slot_name, attrs, tag_meta} | tokens], state) do
    cond do
      state.slots == [] ->
        raise_syntax_error!("slot syntax `<:#{slot_name}>` is only valid inside a component tag", tag_meta, state)

      not is_slot_entry_position(state) ->
        message = "slot entry `<:#{slot_name}>` must be a direct child of its component; use :if or :for on the entry"
        raise_syntax_error!(message, tag_meta, state)

      true ->
        :ok
    end

    {slot_atom, slot_attrs_ast, has_special?, special} = parse_slot_entry(slot_name, attrs, tag_meta, state)

    state
    |> push_substate_to_stack()
    |> push_stack_item({:slot_capture, slot_atom, slot_attrs_ast, has_special?, special})
    |> update_subengine(:handle_begin, [])
    |> continue(tokens)
  end

  # Close slot sub-tag

  defp handle_token([{:close, :slot, slot_name, tag_meta} | tokens], state) do
    [{:slot_capture, slot_atom, slot_attrs_ast, has_special?, special} | rest_stack] = state.stack

    if slot_name != Atom.to_string(slot_atom) do
      raise_syntax_error!("unmatched closing slot </:#{slot_name}>", tag_meta, state)
    end

    state_trimmed = %{state | stack: rest_stack}
    body_ast = invoke_subengine(state_trimmed, :handle_end, [])
    entry_ast = build_slot_entry_ast(body_ast, slot_attrs_ast, has_special?, special)

    state_trimmed
    |> pop_substate_from_stack()
    |> add_slot_entry(slot_atom, entry_ast)
    |> continue(tokens)
  end

  # Close remote component — emit the component vnode with accumulated slot assigns

  defp handle_token([{:close, :remote_component, _name, _close_meta} = token | tokens], state) do
    {{:remote_component, _name, {mod_ast, fun, regular_assigns, has_special?, special}, open_meta}, state} =
      pop_tag!(state, token)

    children_ast = invoke_subengine(state, :handle_end, [])
    state = pop_substate_from_stack(state)
    {slots_map, state} = pop_slots_frame(state)
    slot_assigns_ast = build_slot_assigns_ast(slots_map)
    full_assigns = merge_assigns_with_slots(regular_assigns, slot_assigns_ast, open_meta.line)
    full_assigns = put_children(full_assigns, children_ast, open_meta.line)

    vnode_ast =
      if has_special? do
        build_self_close_component_with_special(special, fn key_ast ->
          build_filament_component_ast(state, mod_ast, fun, full_assigns, key_ast, open_meta.line)
        end)
      else
        build_filament_component_ast(state, mod_ast, fun, full_assigns, nil, open_meta.line)
      end

    state
    |> update_subengine(:handle_expr, ["=", vnode_ast])
    |> continue(tokens)
  end

  # Local function component: `<.name />` is HEEx's call of `name/1`, which a
  # Filament template has no equivalent for.

  defp handle_token([{:local_component, name, _attrs, tag_meta} | _tokens], state) do
    raise_syntax_error!(
      "local function components (`<.#{name}>`) are not supported; render a component module with `<Module />`",
      tag_meta,
      state
    )
  end

  # HTML element (self close)

  defp handle_token([{:tag, name, attrs, %{closing: _} = tag_meta} | tokens], state) do
    attrs = postprocess_attrs(attrs, state)
    validate_phx_attrs!(attrs, tag_meta, state)
    validate_tag_attrs!(attrs, tag_meta, state)

    with {":type", _value, attr_meta} <- List.keyfind(attrs, ":type", 0) do
      raise_syntax_error!(
        "a macro component (:type) needs a closing tag: <#{name} :type={...}></#{name}>",
        attr_meta,
        state
      )
    end

    case pop_special_attrs!(attrs, tag_meta, state) do
      {false, tag_meta, attrs} ->
        state
        |> handle_tag_and_attrs(name, attrs, to_location(tag_meta), true)
        |> continue(tokens)

      {true, new_meta, new_attrs} ->
        state
        |> push_substate_to_stack()
        |> update_subengine(:handle_begin, [])
        |> handle_tag_and_attrs(name, new_attrs, to_location(new_meta), true)
        |> handle_special_expr(new_meta)
        |> continue(tokens)
    end
  end

  # HTML element

  defp handle_token([{:tag, name, attrs, tag_meta} = token | tokens], state) do
    attrs = postprocess_attrs(attrs, state)
    validate_phx_attrs!(attrs, tag_meta, state)
    validate_tag_attrs!(attrs, tag_meta, state)

    case List.keytake(attrs, ":type", 0) do
      {{":type", {:expr, code, _}, _meta}, attrs} ->
        # validate_phx_attrs! already ensured that if :type is present, it is an expression
        handle_macro_component([{:tag, name, attrs, tag_meta} | tokens], code, state)

      nil ->
        case pop_special_attrs!(attrs, tag_meta, state) do
          {false, tag_meta, attrs} ->
            state
            |> push_tag(token)
            |> handle_tag_and_attrs(name, attrs, to_location(tag_meta))
            |> continue(tokens)

          {true, new_meta, new_attrs} ->
            state
            |> push_substate_to_stack()
            |> update_subengine(:handle_begin, [])
            |> push_tag({:tag, name, new_attrs, new_meta})
            |> handle_tag_and_attrs(name, new_attrs, to_location(new_meta))
            |> continue(tokens)
        end
    end
  end

  defp handle_token([{:close, :tag, name, tag_meta} = token | tokens], state) do
    {{:tag, _name, _attrs, tag_open_meta}, state} = pop_tag!(state, token)

    state
    |> update_subengine(:handle_tag, [{:close, name}, to_location(tag_meta)])
    |> handle_special_expr(tag_open_meta)
    |> continue(tokens)
  end

  defp handle_token([], state), do: state

  defp handle_macro_component([{:tag, name, attrs, tag_meta} | after_open], module_string, state) do
    # Macro components work by converting the HEEx tokens into an AST
    # (see Phoenix.Component.MacroComponent) and then calling the transform
    # function on the macro component module, which can return a transformed
    # AST.
    #
    # The AST is limited in functionality and we handle it separately in
    # the handle_ast function.
    #
    # Since Phoenix.LiveView 1.2, `MacroComponent.build_ast/2` no longer
    # scans a raw token stream to find the matching close tag itself: it
    # only accepts an already-finalized `{:block, :tag, ...}` /
    # `{:self_close, :tag, ...}` tree node (the shape
    # `Phoenix.LiveView.TagEngine.Parser` builds internally). Filament's
    # engine doesn't build such a tree for ordinary tags (it streams tags
    # directly to the subengine, tracking open tags with `push_tag`/
    # `pop_tag!` instead), so for macro components specifically we assemble
    # that single finalized node ourselves before calling `build_ast/2`,
    # and compute `rest` (the tokens after the macro component) ourselves
    # too, since `build_ast/2` no longer returns it.
    (Macro.Env.required?(state.caller, Phoenix.Component) or
       Macro.Env.required?(state.caller, Filament.Component)) ||
      raise ArgumentError,
            "macro components are only supported in modules that `use Phoenix.Component` or `use Filament.Component`"

    module = validate_module!(module_string, tag_meta, state)
    {tree_node, rest} = build_macro_component_tree(name, attrs, tag_meta, after_open, state)

    try do
      ast =
        case MacroComponent.build_ast(tree_node, state.caller) do
          {:ok, ast} -> ast
          {:error, message, meta} -> raise_syntax_error!(message, meta, state)
        end

      {module.transform(ast, %{env: state.caller}), rest}
    rescue
      e in ArgumentError ->
        raise_syntax_error!(
          Exception.message(e),
          tag_meta,
          state
        )
    else
      {{:ok, new_ast}, rest} ->
        state
        |> handle_ast(new_ast, tag_meta)
        |> continue(maybe_prune_text_after_macro_component(new_ast, rest))

      {{:ok, new_ast, data}, rest} ->
        Module.put_attribute(state.caller.module, :__macro_components__, {module, data})

        state
        |> handle_ast(new_ast, tag_meta)
        |> continue(maybe_prune_text_after_macro_component(new_ast, rest))

      {other, _rest} ->
        raise ArgumentError,
              "a macro component must return {:ok, ast} or {:ok, ast, data}, got: #{inspect(other)}"
    end
  end

  # Builds the finalized `{:block, :tag, name, attrs, children, meta, close_meta}`
  # tree node that `MacroComponent.build_ast/2` expects for a macro-component
  # tag, by scanning forward through the (still-flat) token stream for the
  # matching close tag - the same kind of pairing `pop_tag!/2` does for
  # ordinary tags, except here we also have to recurse into any nested plain
  # HTML tags to finalize them too, since children must already be in tree
  # form.
  #
  # The self-close clause of `handle_token/2` rejects a self-closing
  # macro-component tag, so only the block form is built here.
  defp build_macro_component_tree(name, attrs, tag_meta, tokens, state) do
    {children, close_meta, rest} = take_macro_component_children(tokens, name, tag_meta, [], state)
    {{:block, :tag, name, attrs, children, tag_meta, close_meta}, rest}
  end

  defp take_macro_component_children([{:close, :tag, name, close_meta} | rest], name, _open_meta, acc, _state) do
    {Enum.reverse(acc), close_meta, rest}
  end

  defp take_macro_component_children([{:text, text, meta} | rest], name, open_meta, acc, state) do
    take_macro_component_children(rest, name, open_meta, [{:text, text, meta} | acc], state)
  end

  defp take_macro_component_children([{:body_expr, value, meta} | rest], name, open_meta, acc, state) do
    take_macro_component_children(rest, name, open_meta, [{:body_expr, value, meta} | acc], state)
  end

  defp take_macro_component_children(
         [{:tag, nested_name, nested_attrs, %{closing: _} = nested_meta} | rest],
         name,
         open_meta,
         acc,
         state
       ) do
    node = {:self_close, :tag, nested_name, nested_attrs, nested_meta}
    take_macro_component_children(rest, name, open_meta, [node | acc], state)
  end

  defp take_macro_component_children(
         [{:tag, nested_name, nested_attrs, nested_meta} | rest],
         name,
         open_meta,
         acc,
         state
       ) do
    {node, rest} = build_macro_component_tree(nested_name, nested_attrs, nested_meta, rest, state)
    take_macro_component_children(rest, name, open_meta, [node | acc], state)
  end

  defp take_macro_component_children([{:expr, _marker, _expr} | _rest], name, open_meta, _acc, state) do
    message = "EEx is not currently supported in macro components (inside <#{name}>)"
    raise_syntax_error!(message, open_meta, state)
  end

  defp take_macro_component_children([{type, _tag_name, _attrs, meta} | _rest], _name, _open_meta, _acc, state)
       when type == :remote_component do
    raise_syntax_error!("function components cannot be nested inside a macro component", meta, state)
  end

  defp take_macro_component_children([{:slot, _slot_name, _attrs, meta} | _rest], _name, _open_meta, _acc, state) do
    raise_syntax_error!("slots cannot be nested inside a macro component", meta, state)
  end

  defp take_macro_component_children([{:close, _type, tag_name, meta} | _rest], name, _open_meta, _acc, state) do
    raise_syntax_error!(
      "unmatched closing tag. Expected </#{name}> for macro component <#{name}>, got: </#{tag_name}>",
      meta,
      state
    )
  end

  defp take_macro_component_children([], name, open_meta, _acc, state) do
    message = "end of template reached without closing tag for <#{name}>"
    raise_syntax_error!(message, open_meta, state)
  end

  # Macro components that return non-empty AST aren't supported under
  # VNodeEngine — the only macro component in our test surface is
  # `Phoenix.LiveView.ColocatedHook`, which strips the script tag and
  # returns empty AST. If a future macro component needs to emit tags or
  # text we'll add the structured emission for this path.
  defp handle_ast(state, "", _tag_open_meta), do: state
  defp handle_ast(state, [], _tag_open_meta), do: state

  defp handle_ast(state, children, tag_open_meta) when is_list(children) do
    Enum.reduce(children, state, &handle_ast(&2, &1, tag_open_meta))
  end

  defp handle_ast(_state, ast, _tag_open_meta) do
    raise ArgumentError,
          "macro component returned non-empty AST under VNodeEngine; " <>
            "only AST-stripping macro components (e.g. ColocatedHook) are supported. " <>
            "Got: #{inspect(ast)}"
  end

  defp validate_module!(module_string, tag_meta, state) do
    module =
      module_string
      |> Code.string_to_quoted!(
        file: state.file,
        line: tag_meta.line,
        column: tag_meta.column
      )
      |> Macro.expand(state.caller)

    if not is_atom(module) do
      raise_syntax_error!(
        "the given macro component #{inspect(module_string)} is not a valid module",
        tag_meta,
        state
      )
    end

    _ = Code.ensure_compiled!(module)

    if not function_exported?(module, :transform, 2) do
      raise_syntax_error!(
        "the given macro component #{inspect(module)} does not implement the `Phoenix.LiveView.MacroComponent` behaviour",
        tag_meta,
        state
      )
    end

    module
  end

  # Pop the given attr from attrs. Raises if the given attr is duplicated within
  # attrs.
  #
  # Examples:
  #
  #   attrs = [{":for", {...}}, {"class", {...}}]
  #   pop_special_attrs!(state, ":for", attrs, %{}, state)
  #   => {%{for: parsed_ast}}, {{":for", {...}}, [{"class", {...}]}}
  #
  #   attrs = [{"class", {...}}]
  #   pop_special_attrs!(state, ":for", attrs, %{}, state)
  #   => {%{}, []}
  defp pop_special_attrs!(attrs, tag_meta, state) do
    Enum.reduce([for: ":for", if: ":if", key: ":key"], {false, tag_meta, attrs}, fn
      {attr, string_attr}, {special_acc, meta_acc, attrs_acc} ->
        attrs_acc
        |> List.keytake(string_attr, 0)
        |> raise_if_duplicated_special_attr!(state)
        |> case do
          {{^string_attr, {:expr, _, _} = expr, meta}, attrs} ->
            parsed_expr = parse_expr!(expr, state.file)
            validate_quoted_special_attr!(string_attr, parsed_expr, meta, state)
            {true, Map.put(meta_acc, attr, parsed_expr), attrs}

          {{^string_attr, _expr, meta}, _attrs} ->
            message = "#{string_attr} must be an expression between {...}"
            raise_syntax_error!(message, meta, state)

          nil ->
            {special_acc, meta_acc, attrs_acc}
        end
    end)
  end

  defp raise_if_duplicated_special_attr!({{attr, _expr, _meta}, attrs} = result, state) do
    case List.keytake(attrs, attr, 0) do
      {{attr, _expr, meta}, _attrs} ->
        message =
          "cannot define multiple #{inspect(attr)} attributes. Another #{inspect(attr)} has already been defined at line #{meta.line}"

        raise_syntax_error!(message, meta, state)

      nil ->
        result
    end
  end

  defp raise_if_duplicated_special_attr!(nil, _state), do: nil

  ## handle_tag_and_attrs

  # `terminal?` distinguishes "no separate close coming" (void `<br>`,
  # self-closing `<br/>`) from "open tag whose close is a separate token".
  defp handle_tag_and_attrs(state, name, attrs, meta, terminal? \\ false) do
    structured_attrs = attrs |> collect_structured_attrs(state) |> live_link(name)
    update_subengine(state, :handle_tag, [{:open, name, structured_attrs, terminal?}, meta])
  end

  # Build a `{:component, Mod, props, key}` vnode tuple constructor.
  # Filament-style components (`<Module />`) lower to `Mod.render(props)` at
  # walk time; the `<Module.fun />` Phoenix HEEx form (with a lowercase fun
  # name) isn't supported here.
  defp build_filament_component_ast(state, mod_ast, fun, assigns, key_ast, line) do
    if fun != :render do
      raise CompileError,
        description: "Filament VNode emission supports `<Module />` (fun=:render) only; got #{inspect(fun)}",
        file: state.file,
        line: line
    end

    {:{}, [line: line], [:component, mod_ast, assigns, key_ast]}
  end

  # Build a self-close component AST when special attrs (`:if`, `:for`, `:key`)
  # are present. Builds the base via the caller-supplied fn, then wraps with
  # `:for` and/or `:if` if requested.
  defp build_self_close_component_with_special(new_meta, base_ast_fn) do
    key_ast = Map.get(new_meta, :key, nil)

    key_ast
    |> base_ast_fn.()
    |> wrap_special(new_meta)
    |> wrap_for_fragment(new_meta)
  end

  # `:for` and `:if` around a component or slot entry. Beside `:for`, `:if`
  # filters each iteration, as in HEEx, so it can read the loop variable.
  defp wrap_special(ast, %{for: for_expr} = special),
    do: {:for, [], [for_expr | List.wrap(special[:if])] ++ [[do: ast]]}

  defp wrap_special(ast, %{if: if_expr}), do: quote(do: if(unquote(if_expr), do: unquote(ast)))
  defp wrap_special(ast, _special), do: ast

  # A component loop becomes `{:fragment, list}` so the surrounding vnode
  # tree treats the iteration output as a flat sequence of children. When
  # `:key` is also present, the component AST already carries the key
  # expression — the loop variable is captured by the closure.
  defp wrap_for_fragment(for_ast, %{for: _}), do: {:fragment, for_ast}
  defp wrap_for_fragment(ast, _special), do: ast

  defp emit_self_close_component(state, ast, tokens) do
    state
    |> update_subengine(:handle_expr, ["=", ast])
    |> continue(tokens)
  end

  defp collect_structured_attrs(attrs, state) do
    # on_key sets the element's id (phx-hook, which needs an id, is rejected already).
    with {"id", _value, attr_meta} <- List.keyfind(attrs, "id", 0), true <- List.keymember?(attrs, "on_key", 0) do
      raise_syntax_error!("id can't be set on an element with on_key, which sets it", attr_meta, state)
    end

    attrs
    |> Enum.flat_map(fn
      {:root, {:expr, _, _} = expr, _attr_meta} ->
        [{:__root__, parse_expr!(expr, state.file)}]

      {name, {:expr, _, _} = expr, _attr_meta} ->
        [{name, parse_expr!(expr, state.file)}]

      {name, {:string, value, _meta}, _attr_meta} ->
        [{name, literal_attribute(value)}]

      {name, nil, _attr_meta} ->
        [{name, true}]
    end)
    |> Enum.flat_map(&transform_event_attr_for_vnode/1)
  end

  # A literal attribute value is HTML source, as in HEEx: its entities are
  # already encoded. Plain values stay portable strings; encoded ones are
  # marked safe so the Web target emits them as written.
  defp literal_attribute(value) do
    if String.contains?(value, "&"), do: {:safe, String.replace(value, ~s("), "&quot;")}, else: value
  end

  # Compile-time `on_*` → `phx-*` + `register_event_handler` rewrite for the
  # vnode codegen path, so VNodeEngine-emitted attrs match the wire format
  # the LiveView adapter dispatches through. Handlers register during the eager vnode
  # render pass, while the component context is active.
  # A `nil` or `false` handler omits the attribute, as HEEx omits `phx-*={nil}`.
  defp transform_event_attr_for_vnode({"on_key", v}) do
    # `on_key` expands into four attrs (`phx-hook`, `data-filament-wire`,
    # `id`, `phx-target`) that share the wire ref and target. Each attr in the
    # vnode's attrs list compiles to an independent expression context, so a
    # `wire_var = ...` binding in one attr's value isn't visible from the
    # next. Emit them as a single `:__attr_group__` whose AST evaluates to a
    # list of attr pairs — VNodeEngine flattens these back into the attrs
    # list at element-build time.
    # Match legacy HTMLEngine convention: `data-filament-wire` carries the
    # raw `fiber_id:slot` ref without the `filament:` prefix. The Filament
    # JS hook on the client side prepends it before pushing the event;
    # `Filament.Test.key_down/2` does the same. The `id` attr is the same
    # raw ref, prefixed with the component's id inside a LiveComponent.
    group_ast =
      quote generated: true do
        case unquote(v) do
          handler when handler in [nil, false] ->
            []

          handler ->
            wire =
              Filament.Hooks.register_event_handler(fn params ->
                mods = %Filament.KeyModifiers{
                  ctrl: params["ctrl"] || false,
                  shift: params["shift"] || false,
                  alt: params["alt"] || false,
                  meta: params["meta"] || false
                }

                handler.(params["key"], mods)
              end)

            # Each tree's refs start at "root", so inside a LiveComponent the
            # id is prefixed with the component's, for one id per page. The
            # hook pushes to its own element, which needs no target in the
            # browser, but `Phoenix.LiveViewTest` routes a hook's event by it.
            target = Filament.Hooks.event_target()
            id = if target, do: "#{target}:#{wire}", else: wire
            [{"phx-hook", "FilamentKey"}, {"data-filament-wire", wire}, {"id", id}, {"phx-target", target}]
        end
      end

    [{:__attr_group__, group_ast}]
  end

  defp transform_event_attr_for_vnode({"on_" <> event, v}) do
    value =
      quote generated: true do
        case unquote(v) do
          handler when handler in [nil, false] -> nil
          handler -> Filament.Hooks.event(handler)
        end
      end

    [{"phx-" <> event, value}]
  end

  defp transform_event_attr_for_vnode(pair), do: [pair]

  # `<a navigate={to}>` and `<a patch={to}>` are HEEx's `<.link>`: the
  # attributes LiveView's client follows over the socket, `replace`
  # replacing the browser's history entry instead of adding one. Only the
  # href is dynamic, so a list of links sends each row's path alone.
  defp live_link(attrs, "a") do
    case Enum.find(attrs, &match?({kind, _} when kind in ["navigate", "patch"], &1)) do
      nil ->
        attrs

      {kind, to} ->
        {replace, attrs} = List.keytake(attrs, "replace", 0) || {nil, attrs}
        link_attrs = link_attrs(if(kind == "navigate", do: "redirect", else: "patch"), to, history(replace))

        Enum.flat_map(attrs, fn
          {^kind, _} -> link_attrs
          pair -> [pair]
        end)
    end
  end

  defp live_link(attrs, _name), do: attrs

  defp history(nil), do: "push"
  defp history({"replace", true}), do: "replace"
  defp history({"replace", value}), do: quote(do: if(unquote(value), do: "replace", else: "push"))

  defp link_attrs(link, to, history), do: [{"href", to}, {"data-phx-link", link}, {"data-phx-link-state", history}]

  defp parse_expr!({:expr, value, %{line: line, column: col}}, file) do
    Code.string_to_quoted!(value, line: line, column: col, file: file)
  end

  defp handle_special_expr(state, tag_meta) do
    case build_special_expr_ast(state, tag_meta) do
      nil ->
        state

      ast ->
        state
        |> pop_substate_from_stack()
        |> update_subengine(:handle_expr, ["=", ast])
    end
  end

  defp build_special_expr_ast(state, %{for: _for_expr, if: if_expr} = tag_meta) do
    for_expr = tag_meta.for
    body = special_loop_body(state, tag_meta)

    for_ast =
      quote do
        for unquote(for_expr), unquote(if_expr), do: unquote(body)
      end

    {:fragment, for_ast}
  end

  defp build_special_expr_ast(state, %{for: _for_expr} = tag_meta) do
    for_expr = tag_meta.for
    body = special_loop_body(state, tag_meta)

    for_ast =
      quote do
        for unquote(for_expr), do: unquote(body)
      end

    {:fragment, for_ast}
  end

  defp build_special_expr_ast(state, %{if: if_expr}) do
    quote do
      if unquote(if_expr), do: unquote(invoke_subengine(state, :handle_end, []))
    end
  end

  defp build_special_expr_ast(state, %{key: _} = tag_meta) do
    raise_syntax_error!("cannot use :key without :for", tag_meta, state)
  end

  defp build_special_expr_ast(_state, %{}), do: nil

  defp special_loop_body(state, tag_meta) do
    body = invoke_subengine(state, :handle_end, [])

    case Map.fetch(tag_meta, :key) do
      {:ok, key} ->
        # Element keys do not own component fibers, but the key expression is
        # still part of the loop's lexical scope and must be evaluated there.
        # The Web template compiler finds the key by the `:filament_key` meta.
        {:__block__, [], [{:=, [filament_key: true], [{:_, [], nil}, key]}, body]}

      :error ->
        body
    end
  end

  ## Slot helpers

  defp push_slots_frame(state), do: %{state | slots: [%{} | state.slots]}

  defp pop_slots_frame(%{slots: [current | rest]} = state), do: {current, %{state | slots: rest}}

  defp add_slot_entry(%{slots: [current | rest]} = state, slot_name, entry_ast) do
    updated = Map.update(current, slot_name, [entry_ast], &(&1 ++ [entry_ast]))
    %{state | slots: [updated | rest]}
  end

  defp build_slot_entry_ast(body_ast, slot_attrs_ast, has_special?, special) do
    entry =
      quote do
        %Filament.Slot.Entry{
          render_fn: fn -> unquote(body_ast) end,
          attrs: unquote(slot_attrs_ast)
        }
      end

    if has_special?, do: wrap_special(entry, special), else: entry
  end

  defp parse_slot_entry(slot_name, attrs, tag_meta, state) do
    for {":" <> special_name, _value, attr_meta} <- attrs, special_name not in ~w(if for) do
      raise_syntax_error!(":#{special_name} is not supported on slot entries", attr_meta, state)
    end

    {has_special?, special, attrs} = pop_special_attrs!(attrs, tag_meta, state)
    {String.to_atom(slot_name), parse_slot_attrs(attrs, state), has_special?, special}
  end

  # `slot :name, default: Mod` in the template's component, declared before render/1.
  defp declared_slot_default(%Macro.Env{module: module}, slot_atom) when is_atom(module) and module != nil do
    with true <- Module.open?(module) and Module.has_attribute?(module, :filament_slots),
         {_name, opts} <- List.keyfind(Module.get_attribute(module, :filament_slots), slot_atom, 0) do
      Keyword.get(opts, :default)
    else
      _ -> nil
    end
  end

  defp declared_slot_default(_caller, _slot_atom), do: nil

  defp parse_slot_attrs(attrs, state) do
    pairs =
      for {name, value, _attr_meta} <- attrs do
        value_ast =
          case value do
            {:expr, _, _} = expr -> parse_expr!(expr, state.file)
            {:string, str, _} -> str
            nil -> true
          end

        {String.to_atom(name), value_ast}
      end

    {:%{}, [], pairs}
  end

  defp build_slot_assigns_ast(slots_map) do
    pairs =
      Enum.map(slots_map, fn {name, entries} ->
        entries_ast = quote(do: Enum.flat_map([unquote_splicing(entries)], &List.wrap/1))
        {name, entries_ast}
      end)

    {:%{}, [], pairs}
  end

  defp merge_assigns_with_slots(regular_assigns, slot_assigns_ast, line) do
    quote line: line, do: Map.merge(unquote(regular_assigns), unquote(slot_assigns_ast))
  end

  # A body of whitespace alone, as around named slots, passes no `children`.
  defp put_children(assigns, children_ast, line) do
    if blank?(children_ast),
      do: assigns,
      else: quote(line: line, do: Map.put(unquote(assigns), :children, unquote(children_ast)))
  end

  defp blank?({:text, text}) when is_binary(text), do: String.trim(text) == ""
  defp blank?({:fragment, children}) when is_list(children), do: Enum.all?(children, &blank?/1)
  defp blank?(_ast), do: false

  defp parse_slot_default(attrs, state) do
    case List.keyfind(attrs, "default", 0) do
      {"default", {:expr, _, _} = expr, _attr_meta} -> parse_expr!(expr, state.file)
      _ -> nil
    end
  end

  ## build_self_close_component_assigns/build_component_assigns

  defp build_self_close_component_assigns(type_component, attrs, line, state) do
    {special, roots, attrs, attr_info} = split_component_attrs(type_component, attrs, state)
    raise_if_let!(special[":let"], state.file)
    {merge_component_attrs(roots, attrs, line), attr_info}
  end

  defp split_component_attrs(type_component, attrs, state) do
    {special, roots, attrs, locs} =
      attrs
      |> Enum.reverse()
      |> Enum.reduce(
        {%{}, [], [], []},
        &split_component_attr(&1, &2, state, type_component)
      )

    {special, roots, attrs, {roots != [], attrs, locs}}
  end

  defp split_component_attr(
         {:root, {:expr, value, %{line: line, column: col}}, _attr_meta},
         {special, r, a, locs},
         state,
         _type_component
       ) do
    quoted_value = Code.string_to_quoted!(value, line: line, column: col, file: state.file)
    quoted_value = quote line: line, do: Map.new(unquote(quoted_value))
    {special, [quoted_value | r], a, locs}
  end

  @special_attrs ~w(:let :if :for :key)
  defp split_component_attr(
         {attr, {:expr, value, %{line: line, column: col} = meta}, attr_meta},
         {special, r, a, locs},
         state,
         _type_component
       )
       when attr in @special_attrs do
    case special do
      %{^attr => {_, attr_meta}} ->
        message = """
        cannot define multiple #{attr} attributes. \
        Another #{attr} has already been defined at line #{meta.line}\
        """

        raise_syntax_error!(message, attr_meta, state)

      %{} ->
        quoted_value = Code.string_to_quoted!(value, line: line, column: col, file: state.file)
        validate_quoted_special_attr!(attr, quoted_value, attr_meta, state)
        {Map.put(special, attr, {quoted_value, attr_meta}), r, a, locs}
    end
  end

  defp split_component_attr({attr, _, meta}, _state, state, {type, component_or_slot}) when attr in @special_attrs do
    message = "#{attr} must be a pattern between {...} in #{type}: #{component_or_slot}"
    raise_syntax_error!(message, meta, state)
  end

  defp split_component_attr({":" <> _ = name, _, meta}, _state, state, {type, component_or_slot}) do
    message = "unsupported attribute #{inspect(name)} in #{type}: #{component_or_slot}"
    raise_syntax_error!(message, meta, state)
  end

  defp split_component_attr(
         {name, {:expr, value, %{line: line, column: col}}, attr_meta},
         {special, r, a, locs},
         state,
         _type_component
       ) do
    quoted_value = Code.string_to_quoted!(value, line: line, column: col, file: state.file)
    {special, r, [{String.to_atom(name), quoted_value} | a], [line_column(attr_meta) | locs]}
  end

  defp split_component_attr({name, {:string, value, _meta}, attr_meta}, {special, r, a, locs}, _state, _type_component) do
    {special, r, [{String.to_atom(name), value} | a], [line_column(attr_meta) | locs]}
  end

  defp split_component_attr({name, nil, attr_meta}, {special, r, a, locs}, _state, _type_component) do
    {special, r, [{String.to_atom(name), true} | a], [line_column(attr_meta) | locs]}
  end

  defp line_column(%{line: line, column: column}), do: {line, column}

  defp merge_component_attrs(roots, attrs, line) do
    entries =
      case {roots, attrs} do
        {[], []} -> [{:%{}, [], []}]
        {_, []} -> roots
        {_, _} -> roots ++ [{:%{}, [], attrs}]
      end

    Enum.reduce(entries, fn expr, acc ->
      quote line: line, do: Map.merge(unquote(acc), unquote(expr))
    end)
  end

  defp decompose_remote_component_tag!(tag_name, tag_meta, state) do
    %{line: line, column: column} = tag_meta

    case tag_name |> String.split(".") |> Enum.reverse() do
      [<<first, _::binary>> = fun_name | [_ | _] = rest] when first in ?a..?z ->
        # Standard Phoenix HEEx: <Module.function /> → Module.function(assigns)
        size = byte_size(tag_name) - byte_size(fun_name) + 1
        aliases = rest |> Enum.reverse() |> Enum.map(&String.to_atom/1)
        fun = String.to_atom(fun_name)
        {{:__aliases__, [line: line, column: column], aliases}, size, fun}

      [_ | _] = parts ->
        # Filament-style: <Module /> or <Alias.Module /> → Module.render(assigns)
        aliases = parts |> Enum.reverse() |> Enum.map(&String.to_atom/1)
        {{:__aliases__, [line: line, column: column], aliases}, byte_size(tag_name), :render}

      _ ->
        message = "invalid tag <#{tag_meta.tag_name}>"
        raise_syntax_error!(message, tag_meta, state)
    end
  end

  defp raise_if_let!(let, file) do
    with {_pattern, %{line: line}} <- let do
      message = ":let is not supported in ~F templates"
      raise CompileError, line: line, file: file, description: message
    end
  end

  defp store_component_call(component, attr_info, slot_info, line, %{caller: caller} = state) do
    module = caller.module

    if module && Module.open?(module) do
      do_store_component_call(module, component, attr_info, slot_info, line, state)
    end
  end

  defp do_store_component_call(module, component, attr_info, slot_info, line, state) do
    pruned_slots = prune_slot_info(slot_info)
    {root?, attrs, locs} = attr_info
    pruned_attrs = attrs_for_call(attrs, locs)

    call = %{
      component: component,
      slots: pruned_slots,
      attrs: pruned_attrs,
      file: state.file,
      line: line,
      root: root?
    }

    # This may still fail under a very specific scenario where
    # we are defining a template dynamically inside a function
    # (most likely a test) that starts running while the module
    # is still open.
    try do
      Module.put_attribute(module, :__components_calls__, call)
    rescue
      _ -> :ok
    end
  end

  defp prune_slot_info(slot_info) do
    for {slot_name, slot_values} <- slot_info, into: %{} do
      values =
        for {tag_meta, {root?, attrs, locs}} <- slot_values do
          %{line: tag_meta.line, root: root?, attrs: attrs_for_call(attrs, locs)}
        end

      {slot_name, values}
    end
  end

  defp attrs_for_call(attrs, locs) do
    for {{attr, value}, {line, column}} <- Enum.zip(attrs, locs),
        do: {attr, {line, column, attr_type(value)}},
        into: %{}
  end

  defp attr_type({:<<>>, _, _} = value), do: {:string, value}
  defp attr_type(value) when is_list(value), do: {:list, value}
  defp attr_type({:%{}, _, _} = value), do: {:map, value}
  defp attr_type(value) when is_binary(value), do: {:string, value}
  defp attr_type(value) when is_integer(value), do: {:integer, value}
  defp attr_type(value) when is_float(value), do: {:float, value}
  defp attr_type(value) when is_boolean(value), do: {:boolean, value}
  defp attr_type(value) when is_atom(value), do: {:atom, value}
  defp attr_type({:fn, _, [{:->, _, [args, _]}]}), do: {:fun, length(args)}
  defp attr_type({:&, _, [{:/, _, [_, arity]}]}), do: {:fun, arity}

  # this could be a &myfun(&1, &2)
  defp attr_type({:&, _, args}) do
    {_ast, arity} =
      Macro.prewalk(args, 0, fn
        {:&, _, [n]} = ast, acc when is_integer(n) ->
          {ast, max(n, acc)}

        ast, acc ->
          {ast, acc}
      end)

    (arity > 0 && {:fun, arity}) || :any
  end

  defp attr_type(_value), do: :any

  ## Helpers

  defp to_location(%{line: line, column: column}), do: [line: line, column: column]

  # removes phx-no-format, etc. and maps phx-hook=".name" to the fully qualified name
  defp postprocess_attrs(attrs, state) do
    attrs_to_remove = ~w(phx-no-format phx-no-curly-interpolation)

    for {key, value, meta} <- attrs,
        key not in attrs_to_remove do
      case {key, value, meta} do
        {"phx-hook", {:string, "." <> name, str_meta}, meta} ->
          {key, {:string, "#{inspect(state.caller.module)}.#{name}", str_meta}, meta}

        _ ->
          {key, value, meta}
      end
    end
  end

  defp validate_tag_attrs!(attrs, %{tag_name: "input"}, state) do
    # warn if using name="id" on an input
    case Enum.find(attrs, &match?({"name", {:string, "id", _}, _}, &1)) do
      {_name, _value, attr_meta} ->
        meta = [
          line: attr_meta.line,
          column: attr_meta.column,
          file: state.file,
          module: state.caller.module,
          function: state.caller.function
        ]

        IO.warn(
          """
          Setting the "name" attribute to "id" on an input tag overrides the ID of the corresponding form element.
          This leads to unexpected behavior, especially when using LiveView, and is not recommended.

          You should use a different value for the "name" attribute, e.g. "_id" and remap the value in the
          corresponding handle_event/3 callback or controller.
          """,
          meta
        )

      _ ->
        :ok
    end
  end

  defp validate_tag_attrs!(attrs, %{tag_name: "a"}, state) do
    case Enum.filter(attrs, &match?({name, _, _} when name in ["navigate", "patch"], &1)) do
      [] ->
        with {"replace", _value, attr_meta} <- List.keyfind(attrs, "replace", 0) do
          raise_syntax_error!("replace goes with navigate or patch on an <a>", attr_meta, state)
        end

      [{name, nil, attr_meta}] ->
        raise_syntax_error!("#{name} on an <a> needs the path to go to: #{name}={...}", attr_meta, state)

      [{name, _value, _attr_meta}] ->
        with {"href", _value, attr_meta} <- List.keyfind(attrs, "href", 0) do
          raise_syntax_error!("an <a> with #{name} takes its href from it; remove href", attr_meta, state)
        end

      [_, {_name, _value, attr_meta} | _] ->
        raise_syntax_error!("an <a> takes one of navigate and patch", attr_meta, state)
    end

    :ok
  end

  defp validate_tag_attrs!(_attrs, _meta, _state), do: :ok

  # Check if `phx-update`, `phx-hook` is present in attrs and raises in case
  # there is no ID attribute set.
  defp validate_phx_attrs!(attrs, meta, state) do
    validate_phx_attrs!(attrs, meta, state, nil, false)
  end

  defp validate_phx_attrs!([], meta, state, attr, false) when attr in ["phx-update", "phx-hook"] do
    message = "attribute \"#{attr}\" requires the \"id\" attribute to be set"

    raise_syntax_error!(message, meta, state)
  end

  defp validate_phx_attrs!([], _meta, _state, _attr, _id?), do: :ok

  # Handle <div phx-update="ignore" {@some_var}>Content</div> since here the ID
  # might be inserted dynamically so we can't raise at compile time.
  defp validate_phx_attrs!([{:root, _, _} | t], meta, state, attr, _id?),
    do: validate_phx_attrs!(t, meta, state, attr, true)

  defp validate_phx_attrs!([{"id", _, _} | t], meta, state, attr, _id?),
    do: validate_phx_attrs!(t, meta, state, attr, true)

  defp validate_phx_attrs!([{"phx-update", {:string, value, _meta}, attr_meta} | t], meta, state, _attr, id?) do
    cond do
      value in ~w(ignore stream replace) ->
        validate_phx_attrs!(t, meta, state, "phx-update", id?)

      value in ~w(append prepend) ->
        line = meta[:line] || state.caller.line

        IO.warn(
          "phx-update=\"#{value}\" is deprecated, please use streams instead",
          Macro.Env.stacktrace(%{state.caller | line: line})
        )

        validate_phx_attrs!(t, meta, state, "phx-update", id?)

      true ->
        message =
          "the value of the attribute \"phx-update\" must be: ignore, stream, append, prepend, or replace"

        raise_syntax_error!(message, attr_meta, state)
    end
  end

  defp validate_phx_attrs!([{"phx-update", _attrs, _} | t], meta, state, _attr, id?) do
    validate_phx_attrs!(t, meta, state, "phx-update", id?)
  end

  defp validate_phx_attrs!([{"phx-hook", _, _} | t], meta, state, _attr, id?),
    do: validate_phx_attrs!(t, meta, state, "phx-hook", id?)

  defp validate_phx_attrs!([{special, value, attr_meta} | t], meta, state, attr, id?)
       when special in ~w(:if :for :type) do
    case value do
      {:expr, _, _} ->
        validate_phx_attrs!(t, meta, state, attr, id?)

      _ ->
        message = "#{special} must be an expression between {...}"
        raise_syntax_error!(message, attr_meta, state)
    end
  end

  defp validate_phx_attrs!([{":" <> name, _, attr_meta} | _], _meta, state, _attr, _id?)
       when name not in ~w(if for key) do
    message = "unsupported attribute :#{name} in tags"
    raise_syntax_error!(message, attr_meta, state)
  end

  defp validate_phx_attrs!([_h | t], meta, state, attr, id?), do: validate_phx_attrs!(t, meta, state, attr, id?)

  defp validate_quoted_special_attr!(attr, quoted_value, attr_meta, state) do
    if attr == ":for" and not match?({:<-, _, [_, _]}, quoted_value) do
      message = ":for must be a generator expression (pattern <- enumerable) between {...}"

      raise_syntax_error!(message, attr_meta, state)
    else
      :ok
    end
  end

  defp expand_with_line(ast, line, env) do
    Macro.expand(ast, %{env | line: line})
  end

  defp raise_syntax_error!(message, meta, state) do
    raise ParseError,
      line: meta.line,
      column: meta.column,
      file: state.file,
      description: message <> ParseError.code_snippet(state.source, meta, state.indentation)
  end
end
