Code.require_file("../support/keep_alive_stub.exs", __DIR__)

defmodule NpcServer.NpcGeminiCompatTest do
  @moduledoc """
  只测试：Gemini Decisions API（`gemini-decision-2`）与 Gemini OpenAI 兼容端点（如 `gemini-helium`）的契约适配。

  - 契约：
    1. `Http.request/2` 支持 `auth: :x_goog_api_key`，只发 `x-goog-api-key` 头、不发 `authorization`；
    2. `Jev` 支持 `api: :gemini_decisions`：请求体发 `input`（不发 `state`）、不附带 TypeSafe 长上下文头，
       `verdict/3` 与 `top1/1` 正常解析 `answers` 应答；
    3. `Registry` 识别 `NPC_JEV_API=gemini_decisions`，构造带 `auth: :x_goog_api_key` 的 `:gemini_decisions` endpoint，
       且 `Registry.jev_model_env/1` 与 `SpendBudget.Config.load!/1` 一致校验 `NPC_JEV_MODEL`；
    4. `ModelUsage` 解析 `:gemini_decisions` 的 `total_input_tokens` / `total_output_tokens`，
       并在 `:openai` 形状下通过 `total_tokens - prompt_tokens` 计入 Gemini 思考 token；
    5. `MindCore.DeepSeek` 多轮工具调用保留 `tool_calls[].extra_content`（如 `thought_signature`），
       且对 Gemini 模型使用标准 `$defs` 并消除 `$defs` 内必填自引用循环（不破坏 `Formats.for_api/1` 的 DeepSeek 严格模式）。
  """
  use ExUnit.Case, async: false
  @moduletag :t0

  alias NpcServer.{Http, Jev, KeepAliveStub, ModelUsage, Registry, Secret}
  alias NpcServer.MindCore.{DeepSeek, Formats, G0, Store}
  alias NpcServer.SpendBudget.Config, as: SpendConfig

  defp with_env(vars, fun) do
    saved = Map.new(vars, fn {k, _} -> {k, System.get_env(k)} end)

    Enum.each(vars, fn
      {k, nil} -> System.delete_env(k)
      {k, v} -> System.put_env(k, v)
    end)

    try do
      fun.()
    after
      Enum.each(saved, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)
    end
  end

  test "Http.request/2 在 auth: :x_goog_api_key 时发送 x-goog-api-key 且不发送 authorization" do
    url = KeepAliveStub.start(fn _conn, :post, _path, _body -> {200, %{"ok" => true}} end)

    endpoint = %{
      url: url <> "/v1beta/decisions",
      key: Secret.wrap("AIzaTestKey123"),
      auth: :x_goog_api_key,
      timeout_ms: 1_000,
      lane: :interactive
    }

    assert {:ok, %{"ok" => true}} = Http.request(endpoint, %{model: "gemini-decision-2"})

    assert_received {:http_request, _conn, %{headers: headers}}
    header_map = Map.new(headers)
    assert header_map["x-goog-api-key"] == "AIzaTestKey123"
    refute Map.has_key?(header_map, "authorization")
  end

  test "Jev :gemini_decisions 发 input 而非 state，不加 TypeSafe 长上下文头，解析 answers 与 usage" do
    profile = %{
      instructions: "Choose one activity.",
      activities:
        Jason.OrderedObject.new([
          {"greet", "Greet the player."},
          {"build", "Continue building."}
        ])
    }

    endpoint = %{
      api: :gemini_decisions,
      auth: :x_goog_api_key,
      url: "http://127.0.0.1:9/v1beta/decisions",
      key: Secret.wrap("AIzaTest"),
      model: "gemini-decision-2",
      timeout_ms: 1_000,
      lane: :interactive
    }

    big_state = String.duplicate("a", 60_000)
    body = Jev.body(endpoint, profile, big_state, "mine stone")

    assert body.model == "gemini-decision-2"
    assert body.input == big_state <> " Planned action: mine stone"
    refute Map.has_key?(body, :state)
    assert Map.has_key?(body.questions, :activity)
    assert Map.has_key?(body.questions, :harm)

    owner = self()

    sender = fn ep, payload ->
      send(owner, {:sent, ep, payload})

      {:ok,
       %{
         "answers" => %{
           "activity" => %{"type" => "choice", "choice" => "greet", "confidence" => 0.91}
         },
         "usage" => %{
           "total_tokens" => 120,
           "total_input_tokens" => 120,
           "total_output_tokens" => 0
         }
       }}
    end

    assert {:ok, resp} =
             Jev.request_selection(
               endpoint,
               body,
               %{cid: 42, operation: :select},
               sender
             )

    assert_received {:sent, sent_ep, ^body}

    refute Enum.any?(Map.get(sent_ep, :headers, []), fn {k, _} ->
             String.downcase(to_string(k)) == "typesafe-danger-zone-long-context"
           end)

    assert {:ok, "greet", 0.91} = Jev.top1(resp)

    # ModelUsage 必须正确提取 Gemini Decisions 的 total_input_tokens / total_output_tokens。
    {{:ok, _}, usage} =
      ModelUsage.request(
        endpoint,
        body,
        %{cid: 42, operation: :select, api: :gemini_decisions},
        sender
      )

    assert usage == %{input_tokens: 120, output_tokens: 0}
  end

  test "Registry 与 SpendBudget.Config 支持 NPC_JEV_API=gemini_decisions" do
    assert Registry.jev_model_env("gemini_decisions") == "NPC_JEV_MODEL"

    env = %{
      "NPC_JEV_API" => "gemini_decisions",
      "NPC_JEV_URL" => "http://127.0.0.1:24655/v1beta/decisions",
      "NPC_JEV_KEY" => "AIzaTestKey123",
      "NPC_JEV_MODEL" => "gemini-decision-2",
      "NPC_REFLECT_API" => "openai",
      "NPC_REFLECT_URL" => "http://127.0.0.1:24655/v1beta/openai/chat/completions",
      "NPC_REFLECT_KEY" => "AIzaTestKey123",
      "NPC_REFLECT_MODEL" => "gemini-helium",
      "NPC_LIFE_HINDSIGHT_URL" => "http://127.0.0.1:24650",
      "NPC_SPEND_LIMIT_CNY" => "50",
      "NPC_SPEND_STOP_RATIO" => "0.9",
      "NPC_SPEND_PRICES_CNY" =>
        Jason.encode!(%{
          "gemini-decision-2" => %{
            "peak" => %{"miss" => 0.73, "hit" => 0.73, "out" => 0},
            "off_peak" => %{"miss" => 0.73, "hit" => 0.73, "out" => 0}
          },
          "gemini-helium" => %{
            "peak" => %{"miss" => 10.95, "hit" => 0.55, "out" => 54.75},
            "off_peak" => %{"miss" => 10.95, "hit" => 0.55, "out" => 54.75}
          }
        })
    }

    with_env(env, fn ->
      cfg = SpendConfig.load!()
      assert Map.has_key?(cfg.prices, "gemini-decision-2")
      assert Map.has_key?(cfg.prices, "gemini-helium")

      params = %{
        "who" => "Lin, a resident",
        "persona" => %{"traits" => %{}, "personal" => "Calm builder."},
        "tools" => %{"1" => "Pickaxe"}
      }

      assert {NpcServer.Brain.MindCore, profile} = Registry.brain("mind_core", params)

      assert %{
               api: :gemini_decisions,
               auth: :x_goog_api_key,
               url: "http://127.0.0.1:24655/v1beta/decisions",
               model: "gemini-decision-2",
               timeout_ms: 10_000,
               lane: :interactive
             } = profile.jev
    end)
  end

  test "MindCore.DeepSeek 多轮工具调用保留 extra_content，Gemini 模型转换 $defs 且计入思考 token" do
    profile = %{
      cid: 1,
      who: "Test",
      groups: [:move, :sense, :act, :build, :inventory, :dialogue, :skill],
      tools: %{1 => "Pickaxe"},
      skills: %{build: %{}, gather: %{}, travel: %{}, dig_cell: %{}},
      spells: %{},
      genesis: false
    }

    outer_tools = Formats.outer_tools(profile)
    # 原 DeepSeek 严格模式不变。
    assert Formats.strict_problems(Formats.for_api(outer_tools)) == []

    # Gemini 形态：把 $def 转为标准 $defs，并移除 $defs 内必填自引用字段 repeat.body 的 required 约束。
    gemini_tools = Formats.for_gemini_api(outer_tools)
    write_exp = Enum.find(gemini_tools, &(&1["function"]["name"] == "write_experience"))
    params = write_exp["function"]["parameters"]
    refute Map.has_key?(params, "$def")
    assert Map.has_key?(params, "$defs")
    assert params["properties"]["steps"]["$ref"] == "#/$defs/node"

    repeat_schema =
      params["$defs"]["node"]["anyOf"]
      |> Enum.find(&Map.has_key?(&1["properties"] || %{}, "repeat"))
      |> get_in(["properties", "repeat"])

    assert repeat_schema["required"] == ["times"]

    # 多轮工具调用保留 extra_content（thought_signature），并正确把 Gemini total_tokens - prompt_tokens 算入 output_tokens。
    owner = self()
    counter = :counters.new(1, [])

    extra = %{"google" => %{"thought_signature" => "sig_abc_123"}}

    request_stub = fn _ep, payload ->
      round = :counters.get(counter, 1) + 1
      :counters.put(counter, 1, round)
      send(owner, {:round_payload, round, payload})

      if round == 1 do
        {:ok,
         %{
           "model" => "gemini-helium",
           "usage" => %{"prompt_tokens" => 90, "completion_tokens" => 17, "total_tokens" => 144},
           "choices" => [
             %{
               "finish_reason" => "tool_calls",
               "message" => %{
                 "role" => "assistant",
                 "content" => nil,
                 "tool_calls" => [
                   %{
                     "id" => "call_1",
                     "type" => "function",
                     "extra_content" => extra,
                     "function" => %{
                       "name" => "write_journal",
                       "arguments" => Jason.encode!(%{"entry" => "checked plaza"})
                     }
                   }
                 ]
               }
             }
           ]
         }}
      else
        {:ok,
         %{
           "model" => "gemini-helium",
           "usage" => %{
             "prompt_tokens" => 160,
             "completion_tokens" => 10,
             "total_tokens" => 170,
             "prompt_tokens_details" => %{"cached_tokens" => 100}
           },
           "choices" => [
             %{
               "finish_reason" => "stop",
               "message" => %{"role" => "assistant", "content" => "done"}
             }
           ]
         }}
      end
    end

    store = Store.new(experiences: G0.experiences())

    ep = %{
      url: "http://127.0.0.1:24655/v1beta/openai/chat/completions",
      key: Secret.wrap("AIzaTest"),
      model: "gemini-helium"
    }

    assert {:ok, _new_store, stats} =
             DeepSeek.run_session(store, :outer, ep, "sys", "user", outer_tools,
               request: request_stub
             )

    assert_receive {:round_payload, 1, p1}
    p1_we = Enum.find(p1.tools, &(&1["function"]["name"] == "write_experience"))
    assert Map.has_key?(p1_we["function"]["parameters"], "$defs")

    assert_receive {:round_payload, 2, p2}
    assistant_msg = Enum.find(p2.messages, &(&1["role"] == "assistant"))
    assert [%{"id" => "call_1", "extra_content" => ^extra}] = assistant_msg["tool_calls"]

    # Round 1: total(144) - prompt(90) = 54 output tokens (含 37 thinking tokens); Round 2: 10 output tokens -> 共 64。
    assert stats.usage.input_tokens == 90 + 160
    assert stats.usage.output_tokens == 54 + 10
    assert stats.usage.cache_read_input_tokens == 100
  end
end
