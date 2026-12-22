defmodule Banter.Conversations do
  @moduledoc """
  The Conversations context: persistence for conversations and their messages.
  """

  import Ecto.Query, warn: false

  alias Banter.Conversations.{Conversation, Message}
  alias Banter.Repo

  ## Conversations

  @doc """
  Lists a user's conversations, most recently active first.
  """
  def list_conversations(%Banter.Accounts.User{} = user) do
    Repo.all(
      from c in Conversation,
        where: c.user_id == ^user.id,
        order_by: [desc: c.updated_at, desc: c.id]
    )
  end

  @doc """
  Gets a single conversation by id, raising if it does not exist.

  This does not check ownership; use `get_user_conversation!/2` from
  user-facing code paths.
  """
  def get_conversation!(id), do: Repo.get!(Conversation, id)

  @doc """
  Gets a single conversation owned by the given user, raising if it does
  not exist or belongs to someone else.
  """
  def get_user_conversation!(%Banter.Accounts.User{} = user, id) do
    Repo.get_by!(Conversation, id: id, user_id: user.id)
  end

  @doc """
  Creates a conversation for a user. `model` is required in `attrs`.
  """
  def create_conversation(%Banter.Accounts.User{} = user, attrs \\ %{}) do
    %Conversation{user_id: user.id}
    |> Conversation.changeset(attrs)
    |> Repo.insert()
  end

  @doc """
  Updates a conversation's title and/or model.
  """
  def update_conversation(%Conversation{} = conversation, attrs) do
    conversation
    |> Conversation.changeset(attrs)
    |> Repo.update()
  end

  @doc """
  Deletes a conversation and all of its messages.
  """
  def delete_conversation(%Conversation{} = conversation) do
    Repo.delete(conversation)
  end

  @doc """
  Returns an `%Ecto.Changeset{}` for tracking conversation changes.
  """
  def change_conversation(%Conversation{} = conversation, attrs \\ %{}) do
    Conversation.changeset(conversation, attrs)
  end

  @doc """
  Sets the conversation title from the first user message, if the
  conversation still has the default title.
  """
  def maybe_retitle(%Conversation{title: title} = conversation, text) do
    if title == Conversation.default_title() do
      new_title =
        text
        |> String.replace(~r/\s+/, " ")
        |> String.trim()
        |> String.slice(0, 60)

      if new_title == "" do
        {:ok, conversation}
      else
        update_conversation(conversation, %{title: new_title})
      end
    else
      {:ok, conversation}
    end
  end

  ## Messages

  @doc """
  Lists the messages of a conversation in chronological order.
  """
  def list_messages(%Conversation{} = conversation) do
    Repo.all(
      from m in Message,
        where: m.conversation_id == ^conversation.id,
        order_by: [asc: m.inserted_at, asc: m.id]
    )
  end

  @doc """
  Appends a message to a conversation and bumps the conversation's
  `updated_at` so listing order reflects recent activity.
  """
  def create_message(%Conversation{} = conversation, attrs) do
    %Message{conversation_id: conversation.id}
    |> Message.changeset(attrs)
    |> Repo.insert()
    |> case do
      {:ok, message} ->
        touch_conversation(conversation)
        {:ok, message}

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  defp touch_conversation(conversation) do
    conversation
    |> Ecto.Changeset.change()
    |> Repo.update(force: true)
  end

  @doc """
  Converts a list of persisted messages into the OpenAI chat completions
  request shape.

  Reasoning is replayed only for assistant messages that made tool calls
  in the current turn (after the last user message), so a reasoning model
  keeps its train of thought across the tool loop without the payload
  growing with every past turn. OpenRouter's `reasoning_details` are sent
  back verbatim; otherwise the reasoning text goes in `reasoning_content`,
  the field llama.cpp, vLLM and DeepSeek-style servers read.
  """
  def messages_for_api(messages) do
    turn_start =
      case Enum.find_index(Enum.reverse(messages), &(&1.role == "user")) do
        nil -> 0
        from_end -> length(messages) - 1 - from_end
      end

    messages
    |> Enum.with_index()
    |> Enum.map(fn {message, index} -> message_for_api(message, index > turn_start) end)
  end

  defp message_for_api(%Message{} = message, current_turn?) do
    api_message =
      %{"role" => message.role, "content" => message.content}
      |> maybe_put("tool_calls", message.tool_calls)
      |> maybe_put("tool_call_id", message.tool_call_id)

    if current_turn? and message.role == "assistant" and message.tool_calls not in [nil, []] do
      put_reasoning_for_api(api_message, message)
    else
      api_message
    end
  end

  defp put_reasoning_for_api(api_message, %Message{reasoning_details: [_ | _] = details}) do
    Map.put(api_message, "reasoning_details", details)
  end

  defp put_reasoning_for_api(api_message, %Message{reasoning: reasoning}) do
    maybe_put(api_message, "reasoning_content", reasoning)
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, []), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  ## Usage Tracking

  alias Banter.Conversations.{MessageUsage, CompactionMessage}

  @doc """
  Creates message usage record from API response.
  """
  def create_message_usage(%Message{} = message, usage) do
    %MessageUsage{
      message_id: message.id,
      conversation_id: message.conversation_id,
      prompt_tokens: Map.get(usage, :prompt_tokens, 0),
      completion_tokens: Map.get(usage, :completion_tokens, 0),
      total_tokens: Map.get(usage, :total_tokens, 0)
    }
    |> Repo.insert()
  end

  @default_compaction_threshold 0.8

  @doc """
  Describes how full the conversation's context window is.

    * `:tokens` - the size of the context as of the newest message
    * `:limit` - the model's context limit, `nil` when unknown (models from
      the global config have none)
    * `:threshold` - the fraction of `:limit` at which compaction runs

  Every request resends the whole history, so the usage reported for the
  latest reply already covers everything before it; summing usage across
  messages would count old messages many times over. Messages newer than
  that report are estimated, as is the whole context when there is no
  report or a compaction has since made it stale.
  """
  def context_usage(%Conversation{} = conversation) do
    model = get_conversation_model(conversation)

    %{
      tokens: context_tokens(conversation),
      limit: model && model.context_limit,
      threshold: compaction_threshold(model)
    }
  end

  @doc """
  Roughly estimates the tokens in `bytes` of text (about 4 bytes each).
  """
  def estimate_tokens(bytes) when is_integer(bytes), do: div(bytes + 3, 4)

  defp compaction_threshold(%{compaction_threshold: %Decimal{} = threshold}),
    do: Decimal.to_float(threshold)

  defp compaction_threshold(_model), do: @default_compaction_threshold

  defp context_tokens(conversation) do
    summaries = list_compaction_summaries(conversation)

    case latest_reported_usage(conversation, List.last(summaries)) do
      nil ->
        summary_bytes = summaries |> Enum.map(&byte_size(&1.summary_content)) |> Enum.sum()
        estimate_tokens(summary_bytes + message_bytes(conversation, 0))

      usage ->
        usage.total_tokens + estimate_tokens(message_bytes(conversation, usage.message_id))
    end
  end

  # Providers that don't report usage are stored as zeros.
  defp latest_reported_usage(conversation, latest_summary) do
    query =
      from u in MessageUsage,
        join: m in assoc(u, :message),
        where: m.conversation_id == ^conversation.id and m.is_compacted == false,
        where: u.total_tokens > 0,
        order_by: [desc: u.message_id],
        limit: 1

    query =
      if latest_summary,
        do: where(query, [u], u.inserted_at > ^latest_summary.inserted_at),
        else: query

    Repo.one(query)
  end

  defp message_bytes(conversation, after_id) do
    from(m in Message,
      where: m.conversation_id == ^conversation.id and m.is_compacted == false,
      where: m.id > ^after_id,
      select: {m.content, m.tool_calls}
    )
    |> Repo.all()
    |> Enum.map(fn {content, tool_calls} ->
      byte_size(content || "") +
        if(tool_calls in [nil, []], do: 0, else: byte_size(Jason.encode!(tool_calls)))
    end)
    |> Enum.sum()
  end

  @doc """
  Gets total token usage for a conversation including all tokens (including compacted).
  """
  def total_usage(%Conversation{} = conversation) do
    result =
      Repo.one!(
        from u in MessageUsage,
          where: u.conversation_id == ^conversation.id,
          select: %{
            prompt_tokens: sum(u.prompt_tokens),
            completion_tokens: sum(u.completion_tokens),
            total_tokens: sum(u.total_tokens)
          }
      )

    %{
      prompt_tokens: result.prompt_tokens || 0,
      completion_tokens: result.completion_tokens || 0,
      total_tokens: result.total_tokens || 0
    }
  end

  @doc """
  Gets the conversation's active model metadata.
  """
  def get_conversation_model(%Conversation{} = conversation) do
    if conversation.llm_model_id do
      Repo.get(Banter.Providers.Model, conversation.llm_model_id)
    else
      nil
    end
  end

  @doc """
  Gets the conversation's active provider.
  """
  def get_conversation_provider(%Conversation{} = conversation) do
    if conversation.provider_id do
      Repo.get(Banter.Providers.Provider, conversation.provider_id)
    else
      nil
    end
  end

  @doc """
  Returns the extra LLM options (`:base_url`, `:api_key`) needed to route
  a conversation's requests through its database-backed provider. Returns
  an empty list for conversations using the globally configured provider.
  """
  def llm_opts_for_conversation(%Conversation{} = conversation) do
    case get_conversation_provider(conversation) do
      nil ->
        []

      provider ->
        [
          base_url: provider.base_url,
          api_key: Banter.Providers.decrypt_api_key(provider)
        ]
    end
  end

  @doc """
  Checks if compaction is needed based on current usage and model context limit.
  """
  def compaction_needed?(%Conversation{} = conversation) do
    case context_usage(conversation) do
      %{limit: nil} -> false
      %{tokens: tokens, limit: limit, threshold: threshold} -> tokens >= floor(limit * threshold)
    end
  end

  ## Compaction

  @doc """
  Lists non-compacted messages in a conversation.
  """
  def list_active_messages(%Conversation{} = conversation) do
    Repo.all(
      from m in Message,
        where: m.conversation_id == ^conversation.id and m.is_compacted == false,
        order_by: [asc: m.inserted_at, asc: m.id]
    )
  end

  @doc """
  Marks messages as compacted.
  """
  def mark_messages_compacted(message_ids) when is_list(message_ids) do
    Repo.update_all(
      from(m in Message, where: m.id in ^message_ids),
      set: [is_compacted: true, updated_at: DateTime.utc_now()]
    )
  end

  @doc """
  Creates a compaction summary record.
  """
  def create_compaction_summary(
        %Conversation{} = conversation,
        summary_content,
        original_message_ids,
        token_count
      ) do
    %CompactionMessage{
      conversation_id: conversation.id,
      summary_content: summary_content,
      original_message_ids: original_message_ids,
      token_count: token_count
    }
    |> Repo.insert()
  end

  @doc """
  Gets all compaction summaries for a conversation, ordered chronologically.
  """
  def list_compaction_summaries(%Conversation{} = conversation) do
    Repo.all(
      from c in CompactionMessage,
        where: c.conversation_id == ^conversation.id,
        order_by: [asc: c.inserted_at, asc: c.id]
    )
  end

  @doc """
  Builds messages for API including compaction summaries as context.
  """
  def messages_for_api_with_compaction(%Conversation{} = conversation) do
    summaries = list_compaction_summaries(conversation)
    active_messages = list_active_messages(conversation)

    messages =
      Enum.flat_map(summaries, fn summary ->
        [
          %{
            "role" => "system",
            "content" => "Previous conversation summary: #{summary.summary_content}"
          }
        ]
      end) ++ messages_for_api(active_messages)

    messages
  end
end
