defmodule Banter.LLM.OpenAI do
  @moduledoc """
  An LLM provider for OpenAI-compatible chat completions APIs.

  Works with OpenRouter (the default), llama.cpp, vLLM, and other
  endpoints that implement `POST /chat/completions` with server-sent
  event streaming. Configure in `config/runtime.exs` via the
  `LLM_BASE_URL`, `LLM_API_KEY`, `LLM_MODEL` and `LLM_MODELS` environment
  variables.

  Per-call `:base_url` and `:api_key` options override the application
  config, which is how database-backed providers (`Banter.Providers`)
  are routed.
  """
  @behaviour Banter.LLM.Provider

  alias Banter.LLM.SSE

  @impl true
  def chat(messages, opts) do
    model = Keyword.get(opts, :model) || config(:model)
    stream_to = Keyword.get(opts, :stream_to)

    if is_nil(model) do
      {:error, "no model configured: set LLM_MODEL or pass the :model option"}
    else
      {:ok, acc} = Agent.start_link(fn -> initial_state() end)

      try do
        messages
        |> request_body(model, Keyword.get(opts, :tools, []))
        |> post(acc, stream_to, opts)
      after
        Agent.stop(acc)
      end
    end
  end

  @doc """
  Lists the models served by an OpenAI-compatible endpoint (`GET /models`).

  Requires `:base_url`; `:api_key` is optional. Neither falls back to the
  application config, so the global key is never sent to another endpoint.

  Only the model id is standard. `:context_limit` and `:supports_tools`
  are filled in from common extensions (OpenRouter, vLLM, Groq,
  llama.cpp) and are `nil` when the server doesn't report them.
  """
  @spec list_models(keyword()) ::
          {:ok,
           [
             %{
               name: String.t(),
               context_limit: pos_integer() | nil,
               supports_tools: boolean() | nil
             }
           ]}
          | {:error, String.t()}
  def list_models(opts) do
    [
      base_url: Keyword.fetch!(opts, :base_url),
      url: "/models",
      headers: auth_headers(Keyword.get(opts, :api_key)),
      retry: false,
      receive_timeout: 15_000
    ]
    |> Keyword.merge(req_options())
    |> Req.new()
    |> Req.get()
    |> case do
      {:ok, %{status: status, body: %{"data" => data}}}
      when status in 200..299 and is_list(data) ->
        models =
          for %{"id" => id} = entry when is_binary(id) and id != "" <- data do
            %{
              name: id,
              context_limit: reported_context_limit(entry),
              supports_tools: reported_tool_support(entry)
            }
          end

        {:ok, models |> Enum.uniq_by(& &1.name) |> Enum.sort_by(& &1.name)}

      {:ok, %{status: status}} when status in 200..299 ->
        {:error, "the endpoint did not return a model list"}

      {:ok, %{status: status, body: %{"error" => %{"message" => message}}}}
      when is_binary(message) ->
        {:error, "HTTP #{status}: #{String.slice(message, 0, 300)}"}

      {:ok, %{status: status}} ->
        {:error, "HTTP #{status}"}

      {:error, exception} ->
        {:error, Exception.message(exception)}
    end
  end

  defp reported_context_limit(entry) do
    meta = if is_map(entry["meta"]), do: entry["meta"], else: %{}

    Enum.find(
      [
        # OpenRouter, vLLM, Groq
        entry["context_length"],
        entry["max_model_len"],
        entry["context_window"],
        # llama.cpp: the running context size, else the model's maximum
        meta["n_ctx"],
        meta["n_ctx_train"]
      ],
      &(is_integer(&1) and &1 > 0)
    )
  end

  # OpenRouter lists the request parameters each model accepts.
  defp reported_tool_support(%{"supported_parameters" => params}) when is_list(params),
    do: "tools" in params

  defp reported_tool_support(_entry), do: nil

  defp request_body(messages, model, tools) do
    body = %{"model" => model, "messages" => messages, "stream" => true}

    case tools do
      [] -> body
      nil -> body
      tools -> Map.put(body, "tools", tools)
    end
  end

  defp post(body, acc, stream_to, opts) do
    on_data = fn {:data, chunk}, {req, resp} ->
      process_chunk(acc, stream_to, chunk)
      {:cont, {req, resp}}
    end

    [
      base_url: Keyword.get(opts, :base_url) || config(:base_url),
      url: "/chat/completions",
      json: body,
      into: on_data,
      headers: headers(opts),
      retry: false,
      receive_timeout: config(:receive_timeout) || 120_000
    ]
    |> Keyword.merge(req_options())
    |> Req.new()
    |> Req.post()
    |> case do
      {:ok, %{status: status}} when status in 200..299 ->
        case Agent.get(acc, fn x -> x end) do
          %{error: nil} = state ->
            {message, usage} = build_result(state)
            {:ok, message, usage}

          %{error: error} ->
            {:error, "LLM request failed: #{error}"}
        end

      {:ok, %{status: status}} ->
        {:error, "LLM request failed (HTTP #{status}): #{error_detail(acc)}"}

      {:error, exception} ->
        {:error, "LLM request failed: #{Exception.message(exception)}"}
    end
  end

  defp headers(opts) do
    auth_headers(Keyword.get(opts, :api_key) || config(:api_key))
  end

  defp auth_headers(key) when key in [nil, ""], do: []
  defp auth_headers(key), do: [{"authorization", "Bearer #{key}"}]

  ## Streaming accumulation

  defp initial_state do
    %{
      buffer: "",
      raw: "",
      content: "",
      reasoning: "",
      reasoning_details: %{},
      tool_calls: %{},
      usage: nil,
      error: nil
    }
  end

  defp process_chunk(acc, stream_to, chunk) do
    events =
      Agent.get_and_update(acc, fn state ->
        {events, rest} = SSE.feed(state.buffer, chunk)
        {events, %{state | buffer: rest, raw: state.raw <> chunk}}
      end)

    Enum.each(events, &handle_event(acc, stream_to, &1))
  end

  defp handle_event(_acc, _stream_to, "[DONE]"), do: :ok

  defp handle_event(acc, stream_to, event) do
    with {:ok, decoded} <- Jason.decode(event) do
      # Providers like OpenRouter report upstream failures mid-stream as an
      # `error` event on an HTTP 200 response.
      if error = decoded["error"] do
        handle_stream_error(acc, error)
      end

      if Map.has_key?(decoded, "usage") do
        handle_usage(acc, decoded["usage"])
      end

      if Map.has_key?(decoded, "choices") do
        case decoded do
          %{"choices" => [%{"delta" => delta} | _]} ->
            handle_delta(acc, stream_to, delta)

          _ ->
            :ok
        end
      else
        :ok
      end
    else
      _ -> :ok
    end
  end

  defp handle_usage(acc, usage) do
    prompt_tokens = usage["prompt_tokens"] || usage["prompt_tokens"] || 0
    completion_tokens = usage["completion_tokens"] || usage["completion_tokens"] || 0

    total_tokens =
      usage["total_tokens"] || usage["total_tokens"] || prompt_tokens + completion_tokens

    Agent.update(
      acc,
      &%{
        &1
        | usage: %{
            prompt_tokens: prompt_tokens,
            completion_tokens: completion_tokens,
            total_tokens: total_tokens
          }
      }
    )
  end

  defp handle_stream_error(acc, error) do
    message =
      case error do
        %{"message" => message} when is_binary(message) -> message
        message when is_binary(message) -> message
        other -> inspect(other)
      end

    Agent.update(acc, &%{&1 | error: message})
  end

  defp handle_delta(acc, stream_to, delta) do
    handle_reasoning(acc, stream_to, delta)

    case delta["content"] do
      text when is_binary(text) and text != "" ->
        Agent.update(acc, &%{&1 | content: &1.content <> text})
        if stream_to, do: send(stream_to, {:llm_text_delta, text})

      _ ->
        :ok
    end

    case delta["tool_calls"] do
      tool_calls when is_list(tool_calls) ->
        Agent.update(acc, &merge_tool_calls(&1, tool_calls))

      _ ->
        :ok
    end
  end

  # Reasoning models stream their thinking separately from `content`:
  # OpenRouter uses `reasoning` (plus structured `reasoning_details`),
  # while llama.cpp, vLLM and DeepSeek-style servers use
  # `reasoning_content`. OpenRouter may send only `reasoning_details`, so
  # fall back to their text for display.
  defp handle_reasoning(acc, stream_to, delta) do
    details = delta["reasoning_details"]

    text =
      case {delta["reasoning"], delta["reasoning_content"]} do
        {text, _} when is_binary(text) and text != "" -> text
        {_, text} when is_binary(text) and text != "" -> text
        _ -> reasoning_details_text(details)
      end

    if text != "" do
      Agent.update(acc, &%{&1 | reasoning: &1.reasoning <> text})
      if stream_to, do: send(stream_to, {:llm_reasoning_delta, text})
    end

    if is_list(details) and details != [] do
      Agent.update(acc, &merge_reasoning_details(&1, details))
    end
  end

  defp reasoning_details_text(details) when is_list(details) do
    Enum.map_join(details, fn
      %{"text" => text} when is_binary(text) -> text
      %{"summary" => summary} when is_binary(summary) -> summary
      _ -> ""
    end)
  end

  defp reasoning_details_text(_details), do: ""

  # Streamed reasoning detail blocks are keyed by `index`: string payloads
  # (`text`, `summary`, `data`) are concatenated, anything else (`type`,
  # `format`, `id`, `signature`) takes the latest non-nil value.
  @concatenated_detail_keys ~w(text summary data)

  defp merge_reasoning_details(state, deltas) do
    Enum.reduce(deltas, state, fn delta, state when is_map(delta) ->
      index = delta["index"] || 0
      existing = Map.get(state.reasoning_details, index, %{})

      merged =
        Enum.reduce(delta, existing, fn
          {_key, nil}, block ->
            block

          {key, value}, block when key in @concatenated_detail_keys and is_binary(value) ->
            Map.update(block, key, value, &(&1 <> value))

          {key, value}, block ->
            Map.put(block, key, value)
        end)

      put_in(state, [:reasoning_details, index], merged)
    end)
  end

  defp merge_tool_calls(state, deltas) do
    Enum.reduce(deltas, state, fn delta, state ->
      index = delta["index"] || 0

      existing =
        Map.get(state.tool_calls, index, %{
          "id" => nil,
          "type" => "function",
          "function" => %{"name" => "", "arguments" => ""}
        })

      merged = %{
        "id" => delta["id"] || existing["id"],
        "type" => delta["type"] || existing["type"],
        "function" => %{
          "name" => existing["function"]["name"] <> (get_in(delta, ["function", "name"]) || ""),
          "arguments" =>
            existing["function"]["arguments"] <> (get_in(delta, ["function", "arguments"]) || "")
        }
      }

      put_in(state, [:tool_calls, index], merged)
    end)
  end

  defp build_message(state) do
    %{content: content, tool_calls: tool_calls} = state

    message =
      %{
        "role" => "assistant",
        "content" => if(content == "", do: nil, else: content)
      }
      |> put_reasoning(state)

    case tool_calls do
      calls when map_size(calls) == 0 ->
        Map.put(message, "tool_calls", nil)

      calls ->
        ordered =
          calls |> Enum.sort_by(fn {index, _} -> index end) |> Enum.map(fn {_, v} -> v end)

        Map.put(message, "tool_calls", ordered)
    end
  end

  # Reasoning keys are only present when the model produced reasoning, so
  # replies from non-reasoning models keep the plain chat-completions shape.
  defp put_reasoning(message, %{reasoning: reasoning, reasoning_details: details}) do
    message =
      if reasoning == "", do: message, else: Map.put(message, "reasoning", reasoning)

    if map_size(details) == 0 do
      message
    else
      ordered =
        details |> Enum.sort_by(fn {index, _} -> index end) |> Enum.map(fn {_, v} -> v end)

      Map.put(message, "reasoning_details", ordered)
    end
  end

  defp build_result(state) do
    %{usage: usage} = state
    message = build_message(state)
    usage_map = usage || %{prompt_tokens: 0, completion_tokens: 0, total_tokens: 0}
    {message, usage_map}
  end

  defp error_detail(acc) do
    case Agent.get(acc, & &1.raw) do
      "" ->
        "no response body"

      raw ->
        case Jason.decode(raw) do
          {:ok, %{"error" => %{"message" => message}}} -> message
          _ -> String.slice(raw, 0, 300)
        end
    end
  end

  ## Config

  defp config(key) do
    :banter
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(key)
  end

  # Options for Req taken from config; provider options like :api_key or
  # :model are not valid Req options and must be filtered out.
  defp req_options do
    :banter
    |> Application.get_env(__MODULE__, [])
    |> Keyword.take([:plug, :finch, :adapter])
  end
end
