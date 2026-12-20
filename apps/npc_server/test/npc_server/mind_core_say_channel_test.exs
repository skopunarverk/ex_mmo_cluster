defmodule NpcServer.MindCoreSayChannelTest do
  @moduledoc """
  MindCore 发言命令的频道契约：MindCore 内部用 "nearby" / "whisper" / "party" 标签，
  发给 Body 的 `:say` 命令必须带 Speech 的整数频道（0 = 附近，1 = 密语，Body 只认 0..1，否则判 `:invalid_command`）。

  - `SAY-CH-1`：真人玩家在附近点名说话（Speech channel 0），边干边聊回复发出 `verb: :say, channel: 0`；
  - `SAY-CH-2`：真人玩家密语（Speech channel 1），回复仍走密语 `channel: 1` 并对准说话人；
  - `SAY-CH-3`：表思考用 `say` 工具主动开口（Accept 产出 `channel: :nearby`），发出 `verb: :say, channel: 0`。

  2026-12-05 青岚生产上三者都曾把字符串 / 原子频道直接交给 Body，NPC 对玩家一句话都说不出（`npc_mind_core_say_rejected reason=:invalid_command`）。
  """
  use ExUnit.Case, async: false

  alias NpcServer.Brain.MindCore
  alias NpcServer.MindCore.Accept
  alias NpcServer.Runtime

  @now %{day: 1, minute: 9 * 60}
  @cid 101
  @player 351_382_016_001
  @conversation 17_779_972_667_885_287_842
  @speaker 4_611_686_018_427_387_923

  defp speech(channel) do
    %{
      channel: channel,
      speaker_id: @speaker,
      speaker_name: "玩家",
      speaker_kind: 0,
      target_id: @cid,
      conversation_id: @conversation,
      turn: 1,
      text: "近来可好？"
    }
  end

  defp dialogue_response(reason, calls, channel \\ 0) do
    owner = self()

    profile = %{
      cid: @cid,
      memory_store: nil,
      tools: %{},
      groups: [:dialogue],
      outer_endpoint: %{url: "http://stub.local", model: "gemini-helium"},
      jev_fn: fn _, _ -> :answer_while_working end,
      outer_fn: fn store, _, _, _ -> {:ok, store} end,
      request: fn _, payload ->
        send(owner, {:reply_budget, payload.max_tokens})

        {:ok,
         %{"choices" => [%{"finish_reason" => reason, "message" => %{"tool_calls" => calls}}]}}
      end
    }

    {[], state} = MindCore.handle_event({:heard, speech(channel)}, MindCore.init(profile))
    assert_receive {:mind_core, _, {:jev, :fact_stop, _, _}} = ev
    {_, state} = MindCore.handle_event(ev, state)
    assert_receive {:mind_core, _, {:dialogue_done, result}} = done
    assert_receive {:reply_budget, budget}
    {cmds, state} = MindCore.handle_event(done, state)
    refute state.workers.dialogue
    {result, cmds, budget}
  end

  defp say_call(args), do: %{"function" => %{"name" => "say", "arguments" => args}}

  test "失真浮点、错误整数与缺失会话号都不能改变来话会话，密语只回原说话人" do
    for args <- [
          %{"target_id" => 4.611686018427388e18, "conversation_id" => 1.7779972667885287e19},
          %{
            "target_id" => 0,
            "conversation_id" => 17_779_972_667_885_287_000,
            "channel" => "nearby"
          },
          %{}
        ] do
      call = say_call(Map.put(args, "text", "还好。"))

      assert {{:ok, _},
              [%{verb: :say, channel: 1, target_id: @speaker, conversation_id: @conversation}], _} =
               dialogue_response("tool_calls", [call], 1)
    end
  end

  test "附近回复保留显式广播，损坏的地址则取说话人，允许更多思考及中文工具参数" do
    for {target, expected} <- [{nil, 0}, {4.611686018427388e18, @speaker}] do
      call = say_call(%{"text" => "大家好", "target_id" => target})

      assert {{:ok, _}, [%{channel: 0, target_id: ^expected, conversation_id: @conversation}],
              1024} =
               dialogue_response("stop", [call])
    end
  end

  @tag :capture_log
  test "未调用工具可沉默，损坏的调用、空白发言和异常结束必须可诊断" do
    assert {:silent, [], _} = dialogue_response("stop", [])

    for {reason, calls} <- [
          {"tool_calls", []},
          {"tool_calls", [say_call("{")]},
          {"tool_calls", [say_call(%{"text" => " "})]},
          {"tool_calls", [say_call(%{"text" => %{}})]},
          {"stop", %{}},
          {"content_filter", []},
          {"length", []}
        ] do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {_, [], _} = dialogue_response(reason, calls)
        end)

      assert log =~ "npc_mind_core_dialogue_failed"
    end
  end

  @tag :capture_log
  test "Runtime 对话完成、拒收、沉默、超时、异常和进程退出均向 Body 撤销思考状态" do
    for result <- [
          {:ok, %{text: "好"}},
          :silent,
          {:error, :timeout},
          {:error, :invalid_json},
          :crash
        ] do
      profile = %{
        memory_store: nil,
        tools: %{},
        groups: [:dialogue],
        jev_fn: fn _, _ -> :answer_while_working end,
        outer_fn: fn store, _, _, _ -> {:ok, store} end,
        dialogue_fn: fn _, _ -> if result == :crash, do: exit(:forced), else: result end
      }

      runtime = Runtime.init({MindCore, profile}, %{cid: @cid})

      try do
        Runtime.handle_event({:heard, speech(0)}, runtime)
        assert_receive {:npc_status_changed, %{thinking: true}}
        assert_receive {:npc_status_changed, %{thinking: false}}

        if match?({:ok, _}, result) do
          assert_receive {:"$gen_cast", {:command, %{verb: :say, id: id}}}

          Runtime.handle_event(
            {:outcome, %{id: id, verb: :say, status: :rejected, reason: :invalid_command}},
            runtime
          )
        end

        refute Map.has_key?(Runtime.observe(runtime).mind_core.active_workers, :dialogue)
      after
        Process.unlink(runtime)
        Process.exit(runtime, :kill)
      end
    end
  end

  defp start_mind(extra) do
    profile =
      Map.merge(
        %{
          cid: @cid,
          who: "石砚，青岚拓荒队营造总工",
          tools: %{1 => :pickaxe},
          groups: [:move, :sense, :act, :build, :inventory, :dialogue, :skill],
          skills: %{build: %{}, gather: %{}, travel: %{}, dig_cell: %{}}
        },
        extra
      )

    {_cmds, mc} =
      MindCore.handle_event(
        {:observation,
         %{self: %{entity_id: @cid, position: {0.0, 516.0, 0.0}}, world_time: @now}},
        MindCore.init(profile)
      )

    mc
  end

  # 真人玩家对本角色说一句，经 Jev answer_while_working 与回复 worker，返回 MindCore 发出的命令。
  defp reply_commands(speech_channel) do
    test_pid = self()

    mc =
      start_mind(%{
        jev_fn: fn _kind, _payload -> "answer_while_working" end,
        dialogue_fn: fn fact, _ctx ->
          send(test_pid, {:dialogue_called, fact})

          {:ok,
           %{
             "text" => "还行。西门台阶刚砌好，夜里小心落脚。",
             "target_id" => fact.data["speaker_id"],
             "conversation_id" => fact.data["conversation_id"]
           }}
        end,
        outer_fn: fn store, _reason, _meta, _ctx -> {:ok, store} end
      })

    mc = drain_outer(mc)

    {[], mc} =
      MindCore.handle_event(
        {:heard,
         %{
           channel: speech_channel,
           speaker_id: @player,
           speaker_name: "dyz_char",
           speaker_kind: 0,
           target_id: @cid,
           conversation_id: 6_293_473_071_284_236_931,
           turn: 1,
           text: "近来可好？"
         }},
        mc
      )

    assert_receive {:mind_core, _, {:jev, :fact_stop, _, _}} = jev_ev, 1_000
    {_cmds, mc} = MindCore.handle_event(jev_ev, mc)
    assert_receive {:dialogue_called, fact}, 1_000
    assert_receive {:mind_core, _, {:dialogue_done, _}} = dlg_ev, 1_000
    {cmds, _mc} = MindCore.handle_event(dlg_ev, mc)
    {fact, cmds}
  end

  defp drain_outer(mc) do
    receive do
      {:mind_core, _, {:outer_done, _}} = ev ->
        {_cmds, mc} = MindCore.handle_event(ev, mc)
        mc
    after
      200 -> mc
    end
  end

  test "SAY-CH-1: 回复附近真人玩家发出整数频道 0" do
    {fact, cmds} = reply_commands(0)

    assert fact.data["channel"] == "nearby"

    assert [
             %{
               verb: :say,
               channel: 0,
               target_id: @player,
               conversation_id: 6_293_473_071_284_236_931
             }
           ] =
             cmds
  end

  test "SAY-CH-2: 回复密语仍走密语频道 1 并对准说话人" do
    {fact, cmds} = reply_commands(1)

    assert fact.data["channel"] == "whisper"
    assert fact.text =~ "whispered privately to you"
    assert [%{verb: :say, channel: 1, target_id: @player}] = cmds
  end

  test "SAY-CH-3: 表思考 say 工具主动开口发出整数频道 0" do
    test_pid = self()

    outer_fn = fn store, _reason, _meta, ctx ->
      {:ok, store, %{action: {:say_action, payload}}} =
        Accept.accept(
          store,
          :outer,
          "say",
          %{"text" => "西门石阶刚落成，来看看。", "target_id" => nil, "conversation_id" => nil},
          ctx.now,
          ctx.profile
        )

      ctx.say_fn.(payload)
      send(test_pid, :outer_said)
      {:ok, store}
    end

    mc = start_mind(%{jev_fn: fn _kind, _payload -> "carry_on" end, outer_fn: outer_fn})

    assert_receive :outer_said, 1_000
    assert_receive {:mind_core, _, {:say_action, _}} = say_ev, 1_000
    {cmds, _mc} = MindCore.handle_event(say_ev, mc)

    assert [%{verb: :say, channel: 0, target_id: 0, conversation_id: 0}] = cmds
  end
end
