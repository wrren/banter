defmodule Banter.LLM.OpenAITest do
  use ExUnit.Case, async: true

  alias Banter.LLM.OpenAI

  defp stub_stream(handler) do
    Req.Test.stub(Banter.LLM.OpenAI, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      handler.(conn, Jason.decode!(body))
    end)
  end

  defp sse(events) do
    Enum.map_join(events ++ ["[DONE]"], "", &"data: #{&1}\n\n")
  end

  test "streams text deltas and returns the assembled message" do
    stub_stream(fn conn, request ->
      assert request["model"] == "test-model"
      assert request["stream"] == true
      assert request["messages"] == [%{"role" => "user", "content" => "hi"}]
      refute Map.has_key?(request, "tools")

      conn
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_resp(
        200,
        sse([
          ~s({"choices":[{"delta":{"role":"assistant"}}]}),
          ~s({"choices":[{"delta":{"content":"Hello"}}]}),
          ~s({"choices":[{"delta":{"content":" world"}}]}),
          ~s({"choices":[{"delta":{},"finish_reason":"stop"}]})
        ])
      )
    end)

    assert {:ok, message, _usage} =
             OpenAI.chat([%{"role" => "user", "content" => "hi"}], stream_to: self())

    assert message == %{"role" => "assistant", "content" => "Hello world", "tool_calls" => nil}
    assert_received {:llm_text_delta, "Hello"}
    assert_received {:llm_text_delta, " world"}
  end

  test "sends tool specs and assembles streamed tool calls" do
    tools = [
      %{
        "type" => "function",
        "function" => %{"name" => "web_search", "parameters" => %{"type" => "object"}}
      }
    ]

    stub_stream(fn conn, request ->
      assert request["tools"] == tools

      conn
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_resp(
        200,
        sse([
          ~s({"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"web_search","arguments":""}}]}}]}),
          ~s({"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\\"query\\":"}}]}}]}),
          ~s({"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\\"elixir\\"}"}}]}}]}),
          ~s({"choices":[{"delta":{},"finish_reason":"tool_calls"}]})
        ])
      )
    end)

    assert {:ok, message, _usage} = OpenAI.chat([], tools: tools, stream_to: self())

    assert %{
             "role" => "assistant",
             "content" => nil,
             "tool_calls" => [
               %{
                 "id" => "call_1",
                 "type" => "function",
                 "function" => %{"name" => "web_search", "arguments" => ~s({"query":"elixir"})}
               }
             ]
           } = message

    refute_received {:llm_text_delta, _}
  end

  test "assembles multiple tool calls in index order" do
    stub_stream(fn conn, _request ->
      conn
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_resp(
        200,
        sse([
          ~s({"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_a","type":"function","function":{"name":"one","arguments":"{}"}}]}}]}),
          ~s({"choices":[{"delta":{"tool_calls":[{"index":1,"id":"call_b","type":"function","function":{"name":"two","arguments":"{}"}}]}}]})
        ])
      )
    end)

    assert {:ok, message, _usage} = OpenAI.chat([], stream_to: self())

    assert %{"tool_calls" => [first, second]} = message
    assert first["id"] == "call_a"
    assert second["id"] == "call_b"
  end

  test "streams reasoning_content separately from the reply" do
    stub_stream(fn conn, _request ->
      conn
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_resp(
        200,
        sse([
          ~s({"choices":[{"delta":{"role":"assistant","content":null,"reasoning_content":"Let me "}}]}),
          ~s({"choices":[{"delta":{"content":null,"reasoning_content":"think."}}]}),
          ~s({"choices":[{"delta":{"content":"Answer"}}]})
        ])
      )
    end)

    assert {:ok, message, _usage} = OpenAI.chat([], stream_to: self())

    assert message == %{
             "role" => "assistant",
             "content" => "Answer",
             "tool_calls" => nil,
             "reasoning" => "Let me think."
           }

    assert_received {:llm_reasoning_delta, "Let me "}
    assert_received {:llm_reasoning_delta, "think."}
    assert_received {:llm_text_delta, "Answer"}
    refute_received {:llm_text_delta, "Let me "}
  end

  test "accumulates OpenRouter reasoning and reasoning_details without doubling" do
    stub_stream(fn conn, _request ->
      conn
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_resp(
        200,
        sse([
          ~s({"choices":[{"delta":{"reasoning":"Hmm, ","reasoning_details":[{"type":"reasoning.text","text":"Hmm, ","format":"anthropic-claude-v1","index":0}]}}]}),
          ~s({"choices":[{"delta":{"reasoning":"ok.","reasoning_details":[{"type":"reasoning.text","text":"ok.","index":0}]}}]}),
          ~s({"choices":[{"delta":{"reasoning_details":[{"type":"reasoning.text","signature":"sig","index":0}]}}]}),
          ~s({"choices":[{"delta":{"reasoning_details":[{"type":"reasoning.encrypted","data":"abc","index":1}]}}]}),
          ~s({"choices":[{"delta":{"content":"Done"}}]})
        ])
      )
    end)

    assert {:ok, message, _usage} = OpenAI.chat([], stream_to: self())

    assert message["content"] == "Done"
    assert message["reasoning"] == "Hmm, ok."

    assert message["reasoning_details"] == [
             %{
               "type" => "reasoning.text",
               "text" => "Hmm, ok.",
               "format" => "anthropic-claude-v1",
               "signature" => "sig",
               "index" => 0
             },
             %{"type" => "reasoning.encrypted", "data" => "abc", "index" => 1}
           ]
  end

  test "falls back to reasoning_details text when no reasoning string is sent" do
    stub_stream(fn conn, _request ->
      conn
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_resp(
        200,
        sse([
          ~s({"choices":[{"delta":{"reasoning_details":[{"type":"reasoning.summary","summary":"Summary.","index":0}]}}]}),
          ~s({"choices":[{"delta":{"content":"Hi"}}]})
        ])
      )
    end)

    assert {:ok, message, _usage} = OpenAI.chat([], stream_to: self())
    assert message["reasoning"] == "Summary."
    assert_received {:llm_reasoning_delta, "Summary."}
  end

  test "returns a useful error on HTTP failure" do
    stub_stream(fn conn, _request ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(401, ~s({"error":{"message":"invalid api key"}}))
    end)

    assert {:error, message} = OpenAI.chat([], stream_to: self())
    assert message =~ "HTTP 401"
    assert message =~ "invalid api key"
  end

  test "returns an error when the stream reports one mid-response" do
    stub_stream(fn conn, _request ->
      conn
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_resp(
        200,
        sse([
          ~s({"choices":[{"delta":{"content":"Hel"}}]}),
          ~s({"error":{"code":502,"message":"upstream timed out"},"choices":[{"delta":{"content":""},"finish_reason":"error"}]})
        ])
      )
    end)

    assert {:error, message} = OpenAI.chat([], stream_to: self())
    assert message =~ "upstream timed out"
  end

  test "uses the model from options over config" do
    stub_stream(fn conn, request ->
      assert request["model"] == "other-model"

      conn
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_resp(200, sse([]))
    end)

    assert {:ok, _, _usage} = OpenAI.chat([], model: "other-model", stream_to: self())
  end

  describe "list_models/1" do
    @opts [base_url: "https://other.test/v1", api_key: "other-key"]

    test "returns sorted models with any reported metadata" do
      Req.Test.stub(OpenAI, fn conn ->
        assert conn.method == "GET"
        assert conn.host == "other.test"
        assert conn.request_path == "/v1/models"
        assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer other-key"]

        Req.Test.json(conn, %{
          "object" => "list",
          "data" => [
            %{"id" => "plain", "object" => "model"},
            %{
              "id" => "openrouter",
              "context_length" => 1000,
              "supported_parameters" => ["tools"]
            },
            %{"id" => "no-tools", "context_length" => 1000, "supported_parameters" => []},
            %{"id" => "vllm", "max_model_len" => 2000},
            %{"id" => "llama", "meta" => %{"n_ctx" => 3000, "n_ctx_train" => 9000}},
            %{"id" => "null-meta", "meta" => nil},
            %{"object" => "malformed"}
          ]
        })
      end)

      assert OpenAI.list_models(@opts) ==
               {:ok,
                [
                  %{name: "llama", context_limit: 3000, supports_tools: nil},
                  %{name: "no-tools", context_limit: 1000, supports_tools: false},
                  %{name: "null-meta", context_limit: nil, supports_tools: nil},
                  %{name: "openrouter", context_limit: 1000, supports_tools: true},
                  %{name: "plain", context_limit: nil, supports_tools: nil},
                  %{name: "vllm", context_limit: 2000, supports_tools: nil}
                ]}
    end

    test "never sends the globally configured key" do
      Req.Test.stub(OpenAI, fn conn ->
        assert Plug.Conn.get_req_header(conn, "authorization") == []
        Req.Test.json(conn, %{"data" => []})
      end)

      assert {:ok, []} = OpenAI.list_models(base_url: "https://other.test/v1")
    end

    test "reports HTTP, transport and format errors" do
      Req.Test.stub(OpenAI, fn conn ->
        conn
        |> Plug.Conn.put_status(401)
        |> Req.Test.json(%{"error" => %{"message" => "bad key"}})
      end)

      assert {:error, "HTTP 401: bad key"} = OpenAI.list_models(@opts)

      Req.Test.stub(OpenAI, &Req.Test.transport_error(&1, :econnrefused))
      assert {:error, "connection refused"} = OpenAI.list_models(@opts)

      Req.Test.stub(OpenAI, &Req.Test.html(&1, "<html></html>"))
      assert {:error, "the endpoint did not return a model list"} = OpenAI.list_models(@opts)
    end
  end
end
