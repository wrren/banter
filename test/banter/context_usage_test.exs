defmodule Banter.ContextUsageTest do
  use Banter.DataCase, async: true

  import Banter.TestFixtures

  alias Banter.{Conversations, Providers}

  setup do
    user = user_fixture()

    {:ok, provider} =
      Providers.create_provider(user.id, %{
        "name" => "p",
        "type" => "openai_compatible",
        "base_url" => "https://provider.test/v1",
        "api_key" => "k"
      })

    {:ok, model} = Providers.create_model(provider.id, %{"name" => "m", "context_limit" => 1000})

    conversation =
      conversation_fixture(user, %{model: "m", provider_id: provider.id, llm_model_id: model.id})

    %{user: user, conversation: conversation}
  end

  defp message(conversation, role, content, total_tokens \\ nil) do
    {:ok, message} = Conversations.create_message(conversation, %{role: role, content: content})

    if total_tokens do
      {:ok, _} = Conversations.create_message_usage(message, %{total_tokens: total_tokens})
    end

    message
  end

  test "uses the latest report, not the sum, plus an estimate of newer messages", %{
    conversation: conversation
  } do
    assert %{tokens: 0, limit: 1000, threshold: 0.8} = Conversations.context_usage(conversation)

    message(conversation, "user", "hi")
    message(conversation, "assistant", "a", 500)
    message(conversation, "user", "more")
    message(conversation, "assistant", "b", 600)
    assert Conversations.context_usage(conversation).tokens == 600
    refute Conversations.compaction_needed?(conversation)

    message(conversation, "user", String.duplicate("x", 800))
    assert Conversations.context_usage(conversation).tokens == 800
    assert Conversations.compaction_needed?(conversation)
  end

  test "estimates when the provider reports no usage", %{conversation: conversation} do
    message(conversation, "user", String.duplicate("x", 40))
    message(conversation, "assistant", String.duplicate("x", 40), 0)
    assert Conversations.context_usage(conversation).tokens == 20
  end

  test "ignores reports made stale by compaction", %{conversation: conversation} do
    old = message(conversation, "user", String.duplicate("x", 4000))
    message(conversation, "assistant", String.duplicate("x", 40), 900)
    assert Conversations.compaction_needed?(conversation)

    {:ok, _} =
      Conversations.create_compaction_summary(
        conversation,
        String.duplicate("s", 80),
        [old.id],
        20
      )

    Conversations.mark_messages_compacted([old.id])
    assert Conversations.context_usage(conversation).tokens == 30
    refute Conversations.compaction_needed?(conversation)

    message(conversation, "assistant", "new", 45)
    assert Conversations.context_usage(conversation).tokens == 45
  end

  test "has no limit for globally configured models", %{user: user} do
    conversation = conversation_fixture(user)
    assert %{limit: nil} = Conversations.context_usage(conversation)
    refute Conversations.compaction_needed?(conversation)
  end
end
