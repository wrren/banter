defmodule BanterWeb.ChatComponents do
  @moduledoc """
  Components for rendering chat conversations in Banter's terminal style.
  """
  use BanterWeb, :html

  alias Phoenix.LiveView.JS

  @tool_result_preview 400

  @doc """
  Renders a single conversation message based on its role.
  """
  attr :id, :string, required: true
  attr :message, :map, required: true

  def chat_message(assigns) do
    ~H"""
    <div id={@id} class="px-4 py-2">
      <%= case @message.role do %>
        <% "user" -> %>
          <.user_message message={@message} />
        <% "assistant" -> %>
          <.assistant_message id={@id} message={@message} />
        <% "tool" -> %>
          <.tool_result id={"#{@id}-result"} message={@message} />
      <% end %>
    </div>
    """
  end

  defp user_message(assigns) do
    ~H"""
    <div class="flex gap-2">
      <span class="text-term-green select-none font-bold">❯</span>
      <div class="min-w-0 whitespace-pre-wrap break-words text-term-fg">{@message.content}</div>
    </div>
    """
  end

  defp assistant_message(assigns) do
    ~H"""
    <div class="space-y-1">
      <.reasoning
        :if={@message.reasoning not in [nil, ""]}
        id={"#{@id}-reasoning"}
        text={@message.reasoning}
      />
      <div :if={@message.content not in [nil, ""]} class="markdown min-w-0">
        {raw(BanterWeb.Markdown.to_html(@message.content))}
      </div>
      <.tool_call_line :for={tool_call <- @message.tool_calls || []} tool_call={tool_call} />
    </div>
    """
  end

  defp tool_call_line(assigns) do
    ~H"""
    <div>
      <span class="text-term-amber select-none">$</span>
      <span class="text-term-cyan">{tool_name(@tool_call)}</span>
      <span class="text-term-faint">{tool_args(@tool_call)}</span>
    </div>
    """
  end

  defp tool_result(assigns) do
    {preview, rest} = split_content(assigns.message.content, @tool_result_preview)

    assigns =
      assigns
      |> assign(:preview, preview)
      |> assign(:rest, rest)
      |> assign(:rest_length, if(rest, do: String.length(rest), else: 0))

    ~H"""
    <div id={@id} class="group/result text-term-dim">
      <span class="text-term-faint select-none">⎿ </span><span class="whitespace-pre-wrap break-words">{@preview}</span>
      <%= if @rest do %>
        <span class="hidden group-[.expanded]/result:inline whitespace-pre-wrap break-words">{@rest}</span>
        <button
          type="button"
          id={"#{@id}-toggle"}
          phx-click={JS.toggle_class("expanded", to: "##{@id}")}
          class="ml-1 cursor-pointer underline decoration-dotted text-term-faint hover:text-term-cyan"
        >
          <span class="group-[.expanded]/result:hidden">… {@rest_length} more</span>
          <span class="hidden group-[.expanded]/result:inline">show less</span>
        </button>
      <% end %>
    </div>
    """
  end

  @doc """
  Renders a model's reasoning as a collapsed block, expandable to the
  full text.
  """
  attr :id, :string, required: true
  attr :text, :string, required: true

  def reasoning(assigns) do
    text = String.trim(assigns.text)
    assigns = assign(assigns, text: text, words: length(String.split(text)))

    ~H"""
    <details id={@id} class="group/reasoning text-[0.9em]">
      <summary class="block w-fit cursor-pointer list-none select-none text-term-faint transition-colors hover:text-term-violet [&::-webkit-details-marker]:hidden">
        <span class="inline-block transition-transform duration-150 group-open/reasoning:rotate-90">
          ›
        </span>
        <span class="text-term-violet/70">∴</span>
        thought · {@words} words
      </summary>
      <%!-- phx-no-format: whitespace-pre-wrap would show the formatter's indentation --%>
      <div
        phx-no-format
        class="mt-1 max-h-[24em] overflow-y-auto whitespace-pre-wrap break-words border-l-2 border-term-violet/30 pl-3 text-term-dim"
      >{@text}</div>
    </details>
    """
  end

  @doc """
  Renders reasoning while it streams: a short, bottom-anchored window
  that follows the newest text (`flex-col-reverse` keeps the scroll
  pinned to the bottom without JS). The stable text and the in-progress
  tail are separate so each token only re-sends the tail.
  """
  attr :stable, :string, required: true
  attr :tail, :string, required: true

  def reasoning_draft(assigns) do
    ~H"""
    <div id="reasoning-draft" class="border-l-2 border-term-violet/40 pl-3 text-[0.9em] text-term-dim">
      <div class="mb-0.5 flex items-center gap-1.5 select-none text-term-violet">
        <span class="animate-pulse">∴</span> thinking…
      </div>
      <div class="flex max-h-[9em] flex-col-reverse overflow-y-auto">
        <div class="whitespace-pre-wrap break-words">{String.trim_leading(@stable)}{@tail}</div>
      </div>
    </div>
    """
  end

  @doc """
  Renders the in-progress assistant reply with a blinking block cursor.

  The stable portion of the reply — everything up to the last newline —
  is rendered as markdown (re-rendered once per completed line, not per
  token); the tail, the line still being written, stays plain text until
  a newline completes it.

  While the model is still reasoning (no reply text yet) its reasoning
  streams in a live window; once the reply starts, the reasoning
  collapses into the same expandable block used for saved messages.
  """
  attr :html, :string, required: true
  attr :tail, :string, required: true
  attr :reasoning_stable, :string, default: ""
  attr :reasoning_tail, :string, default: ""

  def assistant_draft(assigns) do
    assigns =
      assign(assigns,
        replying?: assigns.html != "" or assigns.tail != "",
        reasoning?: assigns.reasoning_stable != "" or assigns.reasoning_tail != ""
      )

    ~H"""
    <div id="assistant-draft" class="space-y-1 px-4 py-2">
      <%= cond do %>
        <% @reasoning? and not @replying? -> %>
          <.reasoning_draft stable={@reasoning_stable} tail={@reasoning_tail} />
        <% @reasoning? -> %>
          <.reasoning id="assistant-draft-reasoning" text={@reasoning_stable <> @reasoning_tail} />
        <% true -> %>
      <% end %>
      <div :if={@replying?}>
        <div :if={@html != ""} class="markdown min-w-0">{raw(@html)}</div>
        <span class="whitespace-pre-wrap break-words text-term-fg">{@tail}</span>
        <span class="banter-cursor text-term-green select-none">▊</span>
      </div>
    </div>
    """
  end

  @doc """
  Renders the status line shown while a run is in progress.
  """
  attr :status, :string, required: true

  def run_status(assigns) do
    ~H"""
    <div id="run-status" class="flex items-center gap-2 px-4 py-1 text-term-dim">
      <.icon name="hero-arrow-path" class="size-3.5 animate-spin text-term-violet" />
      <span>{@status}</span>
    </div>
    """
  end

  @doc """
  Renders how full the model's context window is: a segmented gauge with
  a tick where compaction runs. It turns amber when approaching the tick
  and red past it. `pending` tokens (the reply being streamed) extend the
  fill as a pulsing, dimmer section.

  Without a known `limit` only the token count is shown.
  """
  attr :tokens, :integer, required: true
  attr :pending, :integer, default: 0
  attr :limit, :integer, default: nil
  attr :threshold, :float, required: true

  def context_meter(%{limit: nil} = assigns) do
    ~H"""
    <div id="context-meter" title="Context limit unknown for this model" class="tabular-nums">
      context ~{format_tokens(@tokens + @pending)} tokens
    </div>
    """
  end

  def context_meter(assigns) do
    total = assigns.tokens + assigns.pending
    fraction = total / assigns.limit

    level =
      cond do
        fraction >= assigns.threshold -> "high"
        fraction >= assigns.threshold * 0.75 -> "warn"
        true -> "ok"
      end

    assigns =
      assign(assigns,
        total: total,
        level: level,
        settled_width: percent_width(assigns.tokens / assigns.limit),
        total_width: percent_width(fraction),
        threshold_width: percent_width(assigns.threshold),
        percent: format_percent(fraction)
      )

    ~H"""
    <div
      id="context-meter"
      role="meter"
      aria-label="Context usage"
      aria-valuemin="0"
      aria-valuemax={@limit}
      aria-valuenow={min(@total, @limit)}
      aria-valuetext={"#{@percent} of context used"}
      data-level={@level}
      title={"~#{format_tokens(@total)} of #{format_tokens(@limit)} tokens · older messages are summarized at #{format_percent(@threshold)}"}
      class="flex items-center gap-2 tabular-nums"
    >
      <span>context</span>
      <div class="relative h-[0.7em] w-[9em]">
        <div class="context-meter-track absolute inset-0 bg-term-border">
          <div
            :if={@pending > 0}
            class={[
              "absolute inset-y-0 left-0 animate-pulse opacity-50 transition-[width,background-color] duration-300 ease-out",
              level_bg(@level)
            ]}
            style={"width: #{@total_width}"}
          />
          <div
            id="context-meter-fill"
            class={[
              "absolute inset-y-0 left-0 transition-[width,background-color] duration-700 ease-out",
              level_bg(@level)
            ]}
            style={"width: #{@settled_width}"}
          />
        </div>
        <div
          class="absolute -inset-y-[0.15em] w-px bg-term-dim"
          style={"left: #{@threshold_width}"}
        />
      </div>
      <span class={["transition-colors duration-700", level_text(@level)]}>{@percent}</span>
      <span>{format_tokens(@total)} / {format_tokens(@limit)}</span>
    </div>
    """
  end

  defp level_bg("ok"), do: "bg-term-green"
  defp level_bg("warn"), do: "bg-term-amber"
  defp level_bg("high"), do: "bg-term-red"

  defp level_text("ok"), do: "text-term-dim"
  defp level_text("warn"), do: "text-term-amber"
  defp level_text("high"), do: "text-term-red"

  defp percent_width(fraction), do: "#{Float.round(min(fraction, 1.0) * 100, 1)}%"

  defp format_percent(fraction) when fraction > 0 and fraction < 0.01, do: "<1%"
  defp format_percent(fraction), do: "#{round(fraction * 100)}%"

  defp format_tokens(count) when count >= 999_950, do: "#{short_float(count / 1_000_000)}M"
  defp format_tokens(count) when count >= 1_000, do: "#{short_float(count / 1_000)}k"
  defp format_tokens(count), do: to_string(count)

  # One decimal place, dropped when it is zero: 128.0 -> "128", 12.4 -> "12.4"
  defp short_float(value) do
    value |> :erlang.float_to_binary(decimals: 1) |> String.replace_suffix(".0", "")
  end

  @doc false
  def tool_name(tool_call), do: get_in(tool_call, ["function", "name"]) || "unknown_tool"

  @doc false
  def tool_args(tool_call) do
    args = get_in(tool_call, ["function", "arguments"]) || ""

    if String.length(args) > 120 do
      String.slice(args, 0, 120) <> "…"
    else
      args
    end
  end

  defp split_content(nil, _max), do: {"", nil}

  defp split_content(content, max) do
    if String.length(content) > max do
      {String.slice(content, 0, max), String.slice(content, max..-1//1)}
    else
      {content, nil}
    end
  end
end
