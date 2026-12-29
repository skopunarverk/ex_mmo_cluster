defmodule GateServer.Session.Dispatch do
  @moduledoc """
  Voxim QUIC 会话的体素意图分发：`GateServer.Session.QuicConnection` 的编辑 worker 串行调用 `handle/2`，
  每条意图转给权威 `VoxelRegion.World`，回执与余额经 `:sink` 下发。角色世界意图（工具、生产 1..5、附件、
  prefab 放 / 拆 / 换、发布）经 `SceneServer.Movement.Intent.run/3`，与 NPC Body 同一条裁决；本模块只负责按原帧编码回执。

  ## state 契约

  调用方传入的上下文 map 含 `:sink`、`:status`、`:cid`、`:voxim_overlay`、`:world_ref`、`:player`、`:identity`，
  以及工具／施法所需的 `:received_us`、`:clock_node`。本模块不碰传输私有字段；state 本身即 Intent 的 session。
  """

  require Logger

  alias SceneServer.Movement.Player
  alias GateServer.Session.Sink
  alias MmoContracts.Session.{OrgResult, OrgView}
  alias WorldServer.Org.Wire, as: OrgWire
  alias GateServer.Voxel.ResultFrame

  @intents [
    :voxel_tool_intent,
    :voxel_production_intent,
    :voxel_movable_part_intent,
    :voxel_blueprint_action_intent,
    :voxel_attachment_intent,
    :voxel_mechanism_intent,
    :voxel_prefab_place_v1,
    :voxel_prefab_remove_v1,
    :voxel_prefab_replace_v1,
    :voxel_prefab_publish_v1
  ]

  @doc "Canonical macro targets used both by M1 admission and the existing R6 edit path."
  def voxim_edit_coords({:voxel_edit_intent, request}) do
    {x, y, z} = request.target_world_micro
    [{Integer.floor_div(x, 8), Integer.floor_div(y, 8), Integer.floor_div(z, 8)}]
  end

  def voxim_edit_coords({:voxel_batch_edit_intent, request}),
    do: Enum.map(request.edits, &elem(&1, 0))

  @type state :: map()

  @doc """
  处理一条已解码的上行消息，返回更新后的 state。

  未知消息回通用 `:unknown_message` 错误帧并记日志——协议层只追加不破坏，收到不认识的
  消息说明对端版本更新或编解码漂移，必须可诊断。
  """
  @spec handle(term(), state()) :: {:ok, state()}
  def handle(message, state)

  # WorldProfile 边界门控：隔离账号或关闭经济/主权模块的世界在入口即截断，绝不触碰主世界 PG 表。
  def handle(
        {:wallet_query, request},
        %{
          status: :in_scene,
          world_profile: %MmoContracts.WorldProfile{
            isolation: %{account_isolation: iso},
            modules: %{economy: econ}
          }
        } = state
      )
      when iso == :isolated or not econ do
    {gate, _} = state.sink.ref

    Sink.reliable(gate, state.identity, :control, %MmoContracts.Session.WalletState{
      identity: state.identity,
      balance: 0,
      revision: 0
    })

    emit(state, "economy.wallet", %{request_id: request.request_id, balance: 0, revision: 0})
    {:ok, state}
  end

  def handle(
        {:trade_action, request},
        %{
          status: :in_scene,
          world_profile: %MmoContracts.WorldProfile{
            isolation: %{account_isolation: iso},
            modules: %{economy: econ}
          }
        } = state
      )
      when iso == :isolated or not econ do
    {gate, _} = state.sink.ref

    Sink.reliable(gate, state.identity, :control, %MmoContracts.Session.TradeResult{
      identity: state.identity,
      request_id: request.request_id,
      trade_id: request.trade_id,
      status: 1,
      reason: "module_disabled",
      world_seq: 0
    })

    {:ok, state}
  end

  def handle(
        {:service_directory_query, request},
        %{
          status: :in_scene,
          world_profile: %MmoContracts.WorldProfile{
            isolation: %{account_isolation: :isolated},
            modules: %{economy: false}
          }
        } = state
      ) do
    {gate, _} = state.sink.ref

    Sink.reliable(gate, state.identity, :control, %MmoContracts.Session.ServiceDirectory{
      identity: state.identity,
      request_id: request.request_id,
      endpoints: []
    })

    {:ok, state}
  end

  def handle(
        {:creative_license_action, request},
        %{
          status: :in_scene,
          world_profile: %MmoContracts.WorldProfile{
            isolation: %{account_isolation: iso},
            modules: %{economy: econ}
          }
        } = state
      )
      when iso == :isolated or not econ do
    {gate, _} = state.sink.ref

    Sink.reliable(
      gate,
      state.identity,
      :control,
      creative_error(state.identity, request, :module_disabled)
    )

    {:ok, state}
  end

  def handle(
        {kind, request},
        %{
          status: :in_scene,
          world_profile: %MmoContracts.WorldProfile{
            isolation: %{account_isolation: iso},
            modules: %{economy: econ}
          }
        } = state
      )
      when kind in [:order_board_query, :order_board_action] and (iso == :isolated or not econ) do
    {gate, _} = state.sink.ref

    Sink.reliable(gate, state.identity, :control, %MmoContracts.Session.OrderBoardResult{
      identity: state.identity,
      request_id: request.request_id,
      ok: 0,
      reason: "module_disabled",
      rank: 0,
      reputation: 0,
      payout: 0,
      balance: 0
    })

    {:ok, state}
  end

  def handle(
        {kind, request},
        %{
          status: :in_scene,
          world_profile: %MmoContracts.WorldProfile{
            isolation: %{account_isolation: iso},
            modules: %{economy: econ}
          }
        } = state
      )
      when kind in [:market_query, :market_action] and (iso == :isolated or not econ) do
    {gate, _} = state.sink.ref
    send_market_result(gate, state.identity, request.request_id, 1, "module_disabled", 0, 0, 0)
    {:ok, state}
  end

  def handle(
        {kind, request},
        %{
          status: :in_scene,
          world_profile: %MmoContracts.WorldProfile{
            isolation: %{account_isolation: iso},
            modules: %{economy: econ}
          }
        } = state
      )
      when kind in [:contract_query, :contract_action] and (iso == :isolated or not econ) do
    {gate, _} = state.sink.ref
    send_contract_result(gate, state.identity, request.request_id, 1, "module_disabled", 0, 0, 0)
    {:ok, state}
  end

  def handle(
        {:org_query, request},
        %{
          status: :in_scene,
          world_profile: %MmoContracts.WorldProfile{
            isolation: %{account_isolation: iso},
            modules: %{sovereignty: sov}
          }
        } = state
      )
      when iso == :isolated or not sov do
    send_org_result(state, request.request_id, 0, :module_disabled, 0, 0)
    {:ok, state}
  end

  def handle(
        {:org_action, request},
        %{
          status: :in_scene,
          world_profile: %MmoContracts.WorldProfile{
            isolation: %{account_isolation: iso},
            modules: %{sovereignty: sov}
          }
        } = state
      )
      when iso == :isolated or not sov do
    send_org_result(
      state,
      request.request_id,
      request.action,
      :module_disabled,
      request.target_id,
      0
    )

    {:ok, state}
  end

  def handle(
        {kind, request},
        %{
          status: :in_scene,
          world_profile: %MmoContracts.WorldProfile{
            isolation: %{account_isolation: iso},
            modules: %{sovereignty: sov}
          }
        } = state
      )
      when kind in [:sovereignty_query, :sovereignty_action] and (iso == :isolated or not sov) do
    {gate, _} = state.sink.ref

    Sink.reliable(gate, state.identity, :control, %MmoContracts.Session.SovereigntyResult{
      identity: state.identity,
      request_id: request.request_id,
      ok: 0,
      action: Map.get(request, :action, 0),
      reason: "module_disabled",
      target_id: Map.get(request, :target_id, 0),
      balance: 0
    })

    {:ok, state}
  end

  def handle(
        {:spell_book_sync, request},
        %{
          status: :in_scene,
          world_profile: %MmoContracts.WorldProfile{isolation: %{account_isolation: :isolated}}
        } = state
      ) do
    {gate, _} = state.sink.ref

    send_spell_book_state(gate, state.identity, request.request_id, %{
      spells: [],
      max_spells: 0,
      has_skill_bar: false,
      skill_bar: []
    })

    {:ok, state}
  end

  def handle(
        {:spell_book_action, request},
        %{
          status: :in_scene,
          world_profile: %MmoContracts.WorldProfile{isolation: %{account_isolation: :isolated}}
        } = state
      ) do
    {gate, _} = state.sink.ref

    send_spell_book_result(
      gate,
      state.identity,
      request.request_id,
      request.action,
      1,
      "account_isolated",
      0,
      0
    )

    {:ok, state}
  end

  def handle(
        {:equipment_ready, _request},
        %{
          status: :in_scene,
          world_profile: %MmoContracts.WorldProfile{isolation: %{account_isolation: :isolated}}
        } = state
      ) do
    # 隔离沙盒禁用主线装备/消耗品/物品锻造链路：入场仅安装空装备修饰并跳过装备快照推送，
    # 与下方 equipment_*/item_use_action/item_query/item_craft_action 保持同一隔离契约。
    case Map.get(state, :player) do
      nil ->
        {:ok, state}

      player ->
        case SceneServer.Movement.Player.set_equipment_mods(
               player,
               state.identity,
               MmoContracts.Equipment.mods(MmoContracts.Equipment.empty_sheet())
             ) do
          :ok -> {:ok, state}
          {:error, error} -> {:error, error}
        end
    end
  end

  def handle(
        {kind, request},
        %{
          status: :in_scene,
          world_profile: %MmoContracts.WorldProfile{isolation: %{account_isolation: :isolated}}
        } = state
      )
      when kind in [:equipment_query, :equipment_action, :equipment_invalidated] do
    {gate, _} = state.sink.ref
    reason = if kind == :equipment_action, do: :account_isolated, else: :ok

    send_sheet(
      gate,
      state.identity,
      request.request_id,
      MmoContracts.Equipment.empty_sheet(),
      reason
    )

    {:ok, state}
  end

  def handle(
        {:item_use_action, request},
        %{
          status: :in_scene,
          world_profile: %MmoContracts.WorldProfile{isolation: %{account_isolation: :isolated}}
        } = state
      ) do
    case Map.get(state, :player) do
      nil ->
        {:ok, state}

      player ->
        with :ok <-
               Player.publish_active_effects(
                 player,
                 state.identity,
                 request.request_id,
                 "account_isolated"
               ),
             do: {:ok, state}
    end
  end

  def handle(
        {:item_query, request},
        %{
          status: :in_scene,
          cid: cid,
          world_profile: %MmoContracts.WorldProfile{isolation: %{account_isolation: :isolated}}
        } = state
      ) do
    {gate, _} = state.sink.ref
    push_item_inventory(state, gate, state.identity, cid, request.request_id, [])
    {:ok, state}
  end

  def handle(
        {:item_craft_action, request},
        %{
          status: :in_scene,
          world_profile: %MmoContracts.WorldProfile{isolation: %{account_isolation: :isolated}}
        } = state
      ) do
    craft_reply(state, request, {:error, :account_isolated})
    {:ok, state}
  end

  # 对话复用串行动作 worker；Scene 只处理权威发言，不等待听者模型或记忆写入。
  def handle({:say, request}, %{status: :in_scene} = state) do
    result =
      try do
        state.scene.say(state.scene_ref, state.identity, request)
      catch
        :exit, reason ->
          Logger.warning(
            "dialogue_delivery_unknown request_id=#{request.request_id} reason=#{inspect(reason)}"
          )

          {:error, :delivery_unknown}
      end

    {conversation, turn, reason} =
      case result do
        {:ok, speech} -> {speech.conversation_id, speech.turn, "ok"}
        {:error, reason} -> {0, 0, to_string(reason)}
      end

    {gate, _} = state.sink.ref

    Sink.reliable(gate, state.identity, :control, %MmoContracts.Session.SayResult{
      identity: state.identity,
      request_id: request.request_id,
      conversation_id: conversation,
      turn: turn,
      reason: reason
    })

    emit(state, "dialogue.result", %{
      request_id: request.request_id,
      conversation_id: conversation,
      turn: turn,
      reason: reason
    })

    {:ok, state}
  end

  # 车辆动作与其他编辑共用串行入口。投递超时不能假设未提交，尤其不能重试生成。
  def handle({:vehicle_action, request}, %{status: :in_scene} = state) do
    result =
      try do
        state.scene.vehicle_action(state.scene_ref, state.identity, request)
      catch
        :exit, reason ->
          Logger.warning(
            "vehicle_delivery_unknown request_id=#{request.request_id} reason=#{inspect(reason)}"
          )

          {:error, :delivery_unknown}
      end

    {id, ok, reason} =
      case result do
        {:ok, id} -> {id, 1, "ok"}
        {:error, reason} -> {request.vehicle_id, 0, to_string(reason)}
      end

    {gate, _} = state.sink.ref

    reply = %MmoContracts.Session.VehicleActionResult{
      identity: state.identity,
      request_id: request.request_id,
      vehicle_id: id,
      action_kind: request.action_kind,
      ok: ok,
      reason: reason
    }

    Sink.reliable(gate, state.identity, :control, reply)

    emit(state, "vehicle.action_result", %{
      cid: state.cid,
      scene_id: state.identity.scene_id,
      session_epoch: state.identity.session_epoch,
      request_id: reply.request_id,
      action_kind: reply.action_kind,
      vehicle_id: id,
      ok: ok,
      reason: reason
    })

    {:ok, state}
  end

  # 经济 E1：钱包只读查询复用串行动作 worker，权威余额来自 PostgreSQL 复式账本。
  def handle({:wallet_query, request}, %{status: :in_scene, cid: cid} = state) do
    %{balance: balance, revision: revision} = read_wallet(state, cid)
    {gate, _} = state.sink.ref

    Sink.reliable(gate, state.identity, :control, %MmoContracts.Session.WalletState{
      identity: state.identity,
      balance: balance,
      revision: revision
    })

    emit(state, "economy.wallet", %{
      request_id: request.request_id,
      balance: balance,
      revision: revision
    })

    {:ok, state}
  end

  def handle({:item_use_action, request}, %{status: :in_scene, cid: cid} = state) do
    {gate, _} = state.sink.ref
    world = Map.get(state, :world_mod, VoxelRegion.World)
    ref = state.world_ref
    identity = state.identity

    result =
      with {:ok, slots} <- MmoContracts.Items.decode_slots(request.slots_text),
           {:ok, spec} <- world.inspect_consumable(ref, request.item_id, slots),
           {:ok, token} <-
             Player.reserve_consumable(state.player, identity, request.request_id, spec) do
        use_reserved(state, world, request, slots, spec, token)
      end

    case result do
      :ok ->
        push_item_inventory(state, gate, identity, cid, request.request_id)
        {:ok, state}

      {:error, reason} ->
        Logger.info(
          "item_use_rejected cid=#{cid} item_id=#{request.item_id} request_id=#{request.request_id} reason=#{inspect(reason)}"
        )

        with :ok <-
               Player.publish_active_effects(
                 state.player,
                 identity,
                 request.request_id,
                 format_gameplay_reason(reason)
               ),
             do: {:ok, state}
    end
  end

  def handle({kind, request}, %{status: :in_scene, cid: cid} = state)
      when kind in [:equipment_ready, :equipment_query, :equipment_action, :equipment_invalidated] do
    {gate, _} = state.sink.ref
    world = Map.get(state, :world_mod, VoxelRegion.World)
    ref = state.world_ref

    result =
      case kind do
        :equipment_ready -> world.equipment_state(ref, cid, gate)
        k when k in [:equipment_query, :equipment_invalidated] -> world.equipment_state(ref, cid)
        :equipment_action -> equipment_action(world, ref, cid, request)
      end

    {sheet, reason} =
      case result do
        {:ok, sheet} -> {sheet, :ok}
        {:error, error} when kind == :equipment_action -> {world.equipment_state(ref, cid), error}
        {:error, error} -> {nil, error}
        sheet -> {sheet, :ok}
      end

    install =
      if is_map(sheet),
        do:
          SceneServer.Movement.Player.set_equipment_mods(
            state.player,
            state.identity,
            MmoContracts.Equipment.mods(sheet)
          ),
        else: {:error, reason}

    case install do
      :ok ->
        if kind == :equipment_invalidated,
          do: push_item_inventory(state, gate, state.identity, cid, request.request_id)

        send_sheet(gate, state.identity, request.request_id, sheet, reason)

        if kind == :equipment_ready do
          with :ok <- Player.publish_active_effects(state.player, state.identity, 0, "ok"),
               do: {:ok, state}
        else
          {:ok, state}
        end

      {:error, error} ->
        Logger.warning("equipment_install_failed cid=#{cid} reason=#{inspect(error)}")

        if kind == :equipment_ready do
          {:error, error}
        else
          send_sheet(
            gate,
            state.identity,
            request.request_id,
            MmoContracts.Equipment.empty_sheet(),
            error
          )

          {:ok, state}
        end
    end
  end

  # Hello 67：查询角色权威物品库存。
  def handle({:item_query, request}, %{status: :in_scene, cid: cid} = state) do
    {gate, _} = state.sink.ref
    push_item_inventory(state, gate, state.identity, cid, request.request_id)
    {:ok, state}
  end

  # Hello 67：制作/锻造物品，权威眼位来自角色 owner，冷锻台显式返回可诊断原因；成功后刷新物品与材料余额。
  def handle({:item_craft_action, request}, %{status: :in_scene} = state) do
    case MmoContracts.Items.decode_slots(request.slots_text) do
      {:ok, slots} ->
        station =
          if request.has_station == 1,
            do: {request.station_x, request.station_y, request.station_z}

        craft = %{
          request_id: request.request_id,
          item_id: request.item_id,
          slots: slots,
          station_coord: station
        }

        if player = Map.get(state, :player) do
          reply_to = await_result(state, &craft_reply(state, request, &1))
          SceneServer.Movement.Player.craft_item(player, state.identity, craft, reply_to)
          {:ok, state}
        else
          world = Map.get(state, :world_mod, VoxelRegion.World)

          result =
            with {:ok, actor} <- resolve_actor_context(state),
                 do: world.craft_item(state.world_ref, actor, craft)

          craft_reply(state, request, result)
        end

      error ->
        craft_reply(state, request, error)
    end
  end

  def handle({:remote_surface_query, request}, %{status: :in_scene, cid: cid} = state) do
    {gate, _} = state.sink.ref
    world_mod = Map.get(state, :world_mod, VoxelRegion.World)

    reply =
      with {:ok, actor} <- resolve_actor_context(state),
           {:ok, hit} <- world_mod.remote_surface_query(state.world_ref, actor, request) do
        {x, y, z} = hit.micro
        {birth, occurrence} = hit.owner

        %MmoContracts.Session.RemoteSurfaceResult{
          identity: state.identity,
          request_id: request.request_id,
          ok: 1,
          reason: "ok",
          world_seq: hit.world_seq,
          micro_x: x,
          micro_y: y,
          micro_z: z,
          granularity: hit.granularity,
          material: hit.material,
          owner_birth: birth,
          owner_occurrence: occurrence,
          incarnation: hit.incarnation,
          hit_point: hit.hit_point,
          hit_normal: hit.hit_normal,
          distance_m: hit.distance_m
        }
      else
        {:error, reason} ->
          %MmoContracts.Session.RemoteSurfaceResult{
            identity: state.identity,
            request_id: request.request_id,
            reason: format_gameplay_reason(reason)
          }
      end

    Sink.reliable(gate, state.identity, :control, reply)

    emit(state, "magic.remote_surface_query", %{
      cid: cid,
      request_id: request.request_id,
      purpose: request.purpose,
      ok: reply.ok,
      reason: reply.reason,
      world_seq: reply.world_seq,
      distance_m: reply.distance_m
    })

    {:ok, state}
  end

  # 地脉透视只向施法连接单播，客户端坐标不参与扫描。
  def handle({:prospect_action, request}, %{status: :in_scene, cid: cid} = state) do
    {gate, _} = state.sink.ref
    world_mod = Map.get(state, :world_mod, VoxelRegion.World)

    reply =
      with {:ok, actor} <- resolve_actor_context(state),
           {:ok, result} <- world_mod.prospect(state.world_ref, actor) do
        %MmoContracts.Session.ProspectResult{
          identity: state.identity,
          request_id: request.request_id,
          ok: 1,
          reason: "ok",
          world_seq: result.world_seq,
          duration_ms: result.duration_ms,
          radius_m: result.radius_m,
          cells: Enum.map(result.cells, &struct!(MmoContracts.Session.ProspectCell, &1))
        }
      else
        {:error, reason} ->
          %MmoContracts.Session.ProspectResult{
            identity: state.identity,
            request_id: request.request_id,
            ok: 0,
            reason: format_gameplay_reason(reason),
            world_seq: 0,
            duration_ms: 0,
            radius_m: 0,
            cells: []
          }
      end

    Sink.reliable(gate, state.identity, :control, reply)

    emit(state, "gameplay.prospect", %{
      cid: cid,
      request_id: request.request_id,
      ok: reply.ok,
      world_seq: reply.world_seq,
      cell_count: length(reply.cells),
      radius_m: reply.radius_m,
      duration_ms: reply.duration_ms,
      reason: reply.reason
    })

    {:ok, state}
  end

  # 蓝图操作只在 Gate 解码一次，响应回显已验证的原始文本。
  def handle({:creative_license_action, request}, %{status: :in_scene, cid: cid} = state) do
    {gate, _} = state.sink.ref

    reply =
      case creative_action(state, request) do
        {:ok, mode, price, licensed, copy} ->
          %MmoContracts.Session.CreativeLicenseResult{
            identity: state.identity,
            request_id: request.request_id,
            action: request.action,
            ok: 1,
            reason: "ok",
            target_id: request.target_id,
            mode: mode,
            price: price,
            licensed: if(licensed, do: 1, else: 0),
            new_spell_id: copy
          }

        {:error, reason} ->
          creative_error(state.identity, request, reason)
      end

    Sink.reliable(gate, state.identity, :control, reply)

    if request.action in [2, 4] and reply.ok == 1 do
      %{balance: balance, revision: revision} = read_wallet(state, cid)

      Sink.reliable(gate, state.identity, :control, %MmoContracts.Session.WalletState{
        identity: state.identity,
        balance: balance,
        revision: revision
      })
    end

    if request.action == 4 and reply.ok == 1 do
      send_spell_book_state(
        gate,
        state.identity,
        request.request_id,
        DataService.CharacterSpells.snapshot(cid)
      )
    end

    emit(state, "gameplay.creative_license", %{
      cid: cid,
      request_id: request.request_id,
      action: request.action,
      ok: reply.ok,
      reason: reply.reason
    })

    {:ok, state}
  end

  # 经济 E2：面对面交易复用串行动作 worker；Scene 维护会话状态与距离防骗，双方确认后由
  # CharacterServer.Economy 执行单库 PG ACID 幂等结算，并向双端同步推送最新钱包与材料余额。
  def handle({:trade_action, request}, %{status: :in_scene} = state) do
    scene_outcome =
      try do
        state.scene.trade_action(state.scene_ref, state.identity, request)
      catch
        :exit, reason ->
          Logger.warning(
            "trade_delivery_unknown request_id=#{request.request_id} reason=#{inspect(reason)}"
          )

          {:error, :delivery_unknown}
      end

    {gate, _} = state.sink.ref

    case scene_outcome do
      {:ok, %{trade_id: tid}} ->
        send_trade_result(gate, state.identity, request.request_id, tid, 0, "ok", 0)

        emit(state, "economy.trade_result", %{
          request_id: request.request_id,
          trade_id: tid,
          status: :ok,
          reason: "ok"
        })

      {:error, reason} ->
        reason_str = to_string(reason)

        send_trade_result(
          gate,
          state.identity,
          request.request_id,
          request.trade_id,
          1,
          reason_str,
          0
        )

        emit(state, "economy.trade_result", %{
          request_id: request.request_id,
          trade_id: request.trade_id,
          status: :rejected,
          reason: reason_str
        })

      {:settle, plan} ->
        settle_result = execute_trade_settlement(state, plan)
        notify_trade_settlement_finished(state, plan, settle_result)

        case settle_result do
          {:ok, receipt} ->
            world_seq = Map.get(receipt, :world_seq) || 0

            send_trade_result(
              gate,
              state.identity,
              request.request_id,
              plan.trade_id,
              2,
              "ok",
              world_seq
            )

            push_post_trade_balances(state, plan, request.request_id)

            emit(state, "economy.trade_result", %{
              request_id: request.request_id,
              trade_id: plan.trade_id,
              status: :settled,
              world_seq: world_seq,
              reason: "ok"
            })

          {:error, reason} ->
            reason_str = to_string(reason)

            send_trade_result(
              gate,
              state.identity,
              request.request_id,
              plan.trade_id,
              3,
              reason_str,
              0
            )

            emit(state, "economy.trade_result", %{
              request_id: request.request_id,
              trade_id: plan.trade_id,
              status: :failed,
              reason: reason_str
            })
        end
    end

    {:ok, state}
  end

  # Hello 69：统一服务入口目录（汇总当前 Scene 完好物理设施锚点 + 在线绑定功能 NPC）。
  def handle({:service_directory_query, request}, %{status: :in_scene, cid: cid} = state) do
    {gate, _} = state.sink.ref
    dir_mod = Map.get(state, :service_directory_mod, WorldServer.ServiceDirectory)

    opts = [directory_subscriber: gate] ++ directory_context(state)

    case dir_mod.list_for_scene(state.identity.scene_id, opts) do
      {:ok, entries} ->
        emit(state, "services.directory", %{
          cid: cid,
          request_id: request.request_id,
          count: length(entries)
        })

        Sink.reliable(gate, state.identity, :control, %MmoContracts.Session.ServiceDirectory{
          identity: state.identity,
          request_id: request.request_id,
          endpoints: entries
        })

      {:error, reason} ->
        Logger.warning(
          "service_directory_failed cid=#{cid} scene=#{state.identity.scene_id} reason=#{inspect(reason)}"
        )

        emit(state, "services.directory_failed", %{
          cid: cid,
          request_id: request.request_id,
          reason: reason
        })

        send(gate, {:service_directory_failed, state.identity, request.request_id})
    end

    {:ok, state}
  end

  # Hello 69：查询公共行会（冒险者公会）档案与委托板。
  def handle({:order_board_query, request}, %{status: :in_scene, cid: cid} = state) do
    {gate, _} = state.sink.ref
    orders_mod = Map.get(state, :orders_mod, WorldServer.Orders)

    with {:ok, opts} <- service_context_opts(state),
         {:ok, view} <- orders_mod.query_board(cid, request.target_id, opts),
         :ok <- send_order_board_view(gate, state.identity, request.request_id, view) do
      :ok
    else
      {:error, reason} ->
        Sink.reliable(gate, state.identity, :control, %MmoContracts.Session.OrderBoardResult{
          identity: state.identity,
          request_id: request.request_id,
          ok: 0,
          reason: to_string(reason),
          rank: 0,
          reputation: 0,
          payout: 0,
          balance: 0
        })
    end

    {:ok, state}
  end

  # Hello 69：执行公共行会动作（注册 / 晋升 / 接取委托 / 交付委托），成功后自动推最新委托板与钱包余额。
  def handle({:order_board_action, request}, %{status: :in_scene, cid: cid} = state) do
    {gate, _} = state.sink.ref
    orders_mod = Map.get(state, :orders_mod, WorldServer.Orders)

    with {:ok, opts} <- service_context_opts(state),
         {:ok, res} <-
           orders_mod.execute_action(
             cid,
             request.target_id,
             request.action,
             request.commission_key,
             opts
           ),
         :ok <- MmoContracts.Services.check_reputation(res.reputation) do
      replayed = Map.get(res, :replayed, false)
      payout = if replayed, do: 0, else: res.payout

      Sink.reliable(gate, state.identity, :control, %MmoContracts.Session.OrderBoardResult{
        identity: state.identity,
        request_id: request.request_id,
        ok: 1,
        reason: "ok",
        rank: res.rank,
        reputation: res.reputation,
        payout: payout,
        balance: res.balance
      })

      if payout > 0 do
        %{balance: balance, revision: revision} = read_wallet(state, cid)

        Sink.reliable(gate, state.identity, :control, %MmoContracts.Session.WalletState{
          identity: state.identity,
          balance: balance,
          revision: revision
        })
      end

      with {:ok, view} <- orders_mod.query_board(cid, request.target_id, opts),
           :ok <- send_order_board_view(gate, state.identity, request.request_id, view) do
        :ok
      else
        {:error, reason} ->
          Logger.warning("order_board_refresh_failed cid=#{cid} reason=#{inspect(reason)}")
      end

      emit(state, "orders.action", %{
        cid: cid,
        request_id: request.request_id,
        action: request.action,
        commission_key: request.commission_key,
        ok: 1,
        rank: res.rank,
        replayed: replayed,
        payout: payout
      })
    else
      {:error, reason} ->
        reason_str = to_string(reason)

        Sink.reliable(gate, state.identity, :control, %MmoContracts.Session.OrderBoardResult{
          identity: state.identity,
          request_id: request.request_id,
          ok: 0,
          reason: reason_str,
          rank: 0,
          reputation: 0,
          payout: 0,
          balance: 0
        })

        emit(state, "orders.action", %{
          cid: cid,
          request_id: request.request_id,
          action: request.action,
          commission_key: request.commission_key,
          ok: 0,
          reason: reason_str
        })
    end

    {:ok, state}
  end

  def handle({:org_query, request}, %{status: :in_scene} = state) do
    send_org_view(state, request.request_id)
    {:ok, state}
  end

  def handle({:org_action, request}, %{status: :in_scene, cid: cid} = state) do
    params = Map.take(request, [:target_id, :secondary_id, :value, :text_param])

    case OrgWire.execute_action(cid, request.action, params, []) do
      {:ok, receipt} ->
        send_org_result(
          state,
          request.request_id,
          request.action,
          :ok,
          receipt.target_id,
          receipt.balance
        )

        send_org_view(state, request.request_id)

      {:error, reason} ->
        send_org_result(state, request.request_id, request.action, reason, request.target_id, 0)
    end

    {:ok, state}
  end

  # 查询国家主权 32 m 行政分区、主权核心、宣战、冻结地块与安全寄存库快照。
  def handle({:sovereignty_query, request}, %{status: :in_scene, cid: cid} = state) do
    {gate, _} = state.sink.ref
    sov_wire_mod = Map.get(state, :sovereignty_wire_mod, WorldServer.Sovereignty.Wire)
    world_id = if request.world_id == "", do: "qinglan", else: request.world_id

    opts = [
      zone_x: request.zone_x,
      zone_z: request.zone_z,
      radius_units: request.radius_units
    ]

    case sov_wire_mod.query_snapshot(cid, world_id, opts) do
      {:ok, view} ->
        send_sovereignty_view(gate, state.identity, request.request_id, view)

      {:error, reason} ->
        Sink.reliable(gate, state.identity, :control, %MmoContracts.Session.SovereigntyResult{
          identity: state.identity,
          request_id: request.request_id,
          ok: 0,
          action: 0,
          reason: to_string(reason),
          target_id: 0,
          balance: 0
        })
    end

    {:ok, state}
  end

  # 执行主权指挥台操作（补燃料 / 争夺核心 / 宣战 / 续费 / 打包撤离），成功后热推最新主权视图。
  def handle({:sovereignty_action, request}, %{status: :in_scene, cid: cid} = state) do
    {gate, _} = state.sink.ref
    sov_wire_mod = Map.get(state, :sovereignty_wire_mod, WorldServer.Sovereignty.Wire)
    world_id = if request.world_id == "", do: "qinglan", else: request.world_id

    params = %{
      target_id: request.target_id,
      amount: request.amount,
      param_a: request.param_a,
      param_b: request.param_b,
      text_param: request.text_param
    }

    # 写入只使用会话绑定的世界，不能让客户端另选一套分区政策。
    result =
      with {:ok, opts} <- sovereignty_route(state, request.action) do
        sov_wire_mod.execute_action(
          cid,
          request.action,
          Map.put(params, :world_id, world_id),
          opts
        )
      end

    case result do
      {:ok, res} ->
        Sink.reliable(gate, state.identity, :control, %MmoContracts.Session.SovereigntyResult{
          identity: state.identity,
          request_id: request.request_id,
          ok: 1,
          action: request.action,
          reason: "ok",
          target_id: Map.get(res, :target_id, request.target_id),
          balance: Map.get(res, :balance, 0)
        })

        view_opts = sovereignty_view_opts(request, res)

        case sov_wire_mod.query_snapshot(cid, world_id, view_opts) do
          {:ok, view} ->
            send_sovereignty_view(gate, state.identity, request.request_id, view)

          {:error, why} ->
            Logger.error(
              "sovereignty_refresh_failed cid=#{cid} request_id=#{request.request_id} reason=#{inspect(why)}"
            )
        end

        emit(state, "sovereignty.action", %{
          cid: cid,
          request_id: request.request_id,
          action: request.action,
          target_id: Map.get(res, :target_id, request.target_id),
          ok: 1
        })

      {:error, reason} ->
        reason_str = format_gameplay_reason(reason)

        Sink.reliable(gate, state.identity, :control, %MmoContracts.Session.SovereigntyResult{
          identity: state.identity,
          request_id: request.request_id,
          ok: 0,
          action: request.action,
          reason: reason_str,
          target_id: request.target_id,
          balance: 0
        })

        emit(state, "sovereignty.action", %{
          cid: cid,
          request_id: request.request_id,
          action: request.action,
          target_id: request.target_id,
          ok: 0,
          reason: reason_str
        })
    end

    {:ok, state}
  end

  # 经济 E3：EVE 式区域订单簿市场查询（校验同 Scene 与权威位置后返回盘口与个人待领交付箱）。
  def handle({:market_query, request}, %{status: :in_scene, cid: cid} = state) do
    market_mod = Map.get(state, :market_mod, CharacterServer.Market)
    {gate, _} = state.sink.ref

    with {:ok, opts} <- service_context_opts(state),
         {:ok, view} <-
           market_mod.query(
             request.hub_id,
             cid,
             [asset_kind: request.asset_kind, asset_id: request.asset_id] ++ opts
           ) do
      send_market_view(gate, state.identity, request.request_id, view)
    else
      {:error, reason} ->
        send_market_result(
          gate,
          state.identity,
          request.request_id,
          1,
          to_string(reason),
          0,
          0,
          0
        )
    end

    {:ok, state}
  end

  # 经济 E3：区域市场动作（挂限价买/卖单、即时吃买/卖单、撤单、领取待领交付箱）。
  def handle({:market_action, request}, %{status: :in_scene, cid: cid} = state) do
    market_mod = Map.get(state, :market_mod, CharacterServer.Market)
    {gate, _} = state.sink.ref

    req_map = %{
      hub_id: request.hub_id,
      cid: cid,
      request_id: request.request_id,
      action: request.action,
      order_id: request.order_id,
      asset_kind: request.asset_kind,
      asset_id: request.asset_id,
      unit_price: request.unit_price,
      quantity: request.quantity
    }

    with {:ok, opts} <- service_context_opts(state),
         {:ok, res} <- market_mod.execute(req_map, opts) do
      send_market_result(
        gate,
        state.identity,
        request.request_id,
        0,
        "ok",
        res.order_id,
        res.filled_qty,
        res.balance,
        res.world_seq
      )

      # 成功后向本端回推最新钱包余额、变动后的材料余额（若涉及 World）与刷新盘口。
      %{balance: bal, revision: rev} = read_wallet(state, cid)

      Sink.reliable(gate, state.identity, :control, %MmoContracts.Session.WalletState{
        identity: state.identity,
        balance: bal,
        revision: rev
      })

      if (Map.get(res, :assets_changed, false) or res.world_seq > 0) and
           Map.get(state, :world_ref) != nil do
        world_mod = Map.get(state, :world_mod, VoxelRegion.World)

        for row <- world_mod.material_balances(state.world_ref, cid) do
          send_encoded(
            state,
            {:voxel_material_balance, Map.put(row, :request_id, request.request_id)}
          )
        end
      end

      emit(state, "economy.market_result", %{
        request_id: request.request_id,
        hub_id: request.hub_id,
        action: request.action,
        status: :ok,
        order_id: res.order_id,
        filled_qty: res.filled_qty,
        world_seq: res.world_seq
      })
    else
      {:error, reason} ->
        reason_str = to_string(reason)
        send_market_result(gate, state.identity, request.request_id, 1, reason_str, 0, 0, 0)

        emit(state, "economy.market_result", %{
          request_id: request.request_id,
          hub_id: request.hub_id,
          action: request.action,
          status: :rejected,
          reason: reason_str
        })
    end

    {:ok, state}
  end

  # 经济 E4（Hello 56）：阵营声望/费率/金库摘要与多物料打包合约查询。
  def handle({:contract_query, request}, %{status: :in_scene, cid: cid} = state) do
    contracts_mod = Map.get(state, :contracts_mod, CharacterServer.Contracts)
    {gate, _} = state.sink.ref

    with {:ok, opts} <- service_context_opts(state),
         {:ok, view} <- contracts_mod.query(request.hub_id, cid, [scope: request.scope] ++ opts) do
      send_contract_view(gate, state.identity, request.request_id, view)
    else
      {:error, reason} ->
        send_contract_result(
          gate,
          state.identity,
          request.request_id,
          1,
          to_string(reason),
          0,
          0,
          0
        )
    end

    {:ok, state}
  end

  # 经济 E4（Hello 56）：多物料打包合约动作（创建 / 承接 / 撤销）。
  def handle({:contract_action, request}, %{status: :in_scene, cid: cid} = state) do
    contracts_mod = Map.get(state, :contracts_mod, CharacterServer.Contracts)
    {gate, _} = state.sink.ref

    req_map = %{
      hub_id: request.hub_id,
      cid: cid,
      request_id: request.request_id,
      action: request.action,
      contract_id: request.contract_id,
      assignee_cid: request.assignee_cid,
      offer_currency: request.offer_currency,
      ask_currency: request.ask_currency,
      offer_assets:
        Enum.map(request.offer_assets, fn a -> %{kind: a.kind, id: a.id, amount: a.amount} end),
      ask_assets:
        Enum.map(request.ask_assets, fn a -> %{kind: a.kind, id: a.id, amount: a.amount} end),
      ttl_hours: if(request.ttl_hours > 0, do: request.ttl_hours, else: 72)
    }

    with {:ok, opts} <- service_context_opts(state),
         {:ok, res} <- contracts_mod.execute(req_map, opts) do
      send_contract_result(
        gate,
        state.identity,
        request.request_id,
        0,
        "ok",
        res.contract_id,
        res.balance,
        res.world_seq
      )

      %{balance: bal, revision: rev} = read_wallet(state, cid)

      Sink.reliable(gate, state.identity, :control, %MmoContracts.Session.WalletState{
        identity: state.identity,
        balance: bal,
        revision: rev
      })

      if (Map.get(res, :assets_changed, false) or res.world_seq > 0) and
           Map.get(state, :world_ref) != nil do
        world_mod = Map.get(state, :world_mod, VoxelRegion.World)

        for row <- world_mod.material_balances(state.world_ref, cid) do
          send_encoded(
            state,
            {:voxel_material_balance, Map.put(row, :request_id, request.request_id)}
          )
        end
      end

      emit(state, "economy.contract_result", %{
        request_id: request.request_id,
        hub_id: request.hub_id,
        action: request.action,
        status: :ok,
        contract_id: res.contract_id,
        world_seq: res.world_seq
      })
    else
      {:error, reason} ->
        reason_str = to_string(reason)
        send_contract_result(gate, state.identity, request.request_id, 1, reason_str, 0, 0, 0)

        emit(state, "economy.contract_result", %{
          request_id: request.request_id,
          hub_id: request.hub_id,
          action: request.action,
          status: :rejected,
          reason: reason_str
        })
    end

    {:ok, state}
  end

  # Hello 50：登录接纳后自动下发一次云端法术书与 9 格战斗技能栏快照（request_id = 0）。
  def handle({:spell_book_sync, request}, %{status: :in_scene, cid: cid} = state) do
    spell_book_mod = Map.get(state, :spell_book_mod, DataService.CharacterSpells)
    {gate, _} = state.sink.ref
    snap = spell_book_mod.snapshot(cid)
    send_spell_book_state(gate, state.identity, request.request_id, snap)

    emit(state, "spell_book.sync", %{
      request_id: request.request_id,
      spell_count: length(snap.spells),
      has_skill_bar: snap.has_skill_bar
    })

    {:ok, state}
  end

  # Hello 50：云端法术书与战斗技能栏上行操作（0=list, 1=create, 2=update, 3=delete, 4=save_skill_bar）。
  def handle({:spell_book_action, request}, %{status: :in_scene, cid: cid} = state) do
    spell_book_mod = Map.get(state, :spell_book_mod, DataService.CharacterSpells)
    {gate, _} = state.sink.ref

    case request.action do
      0 ->
        snap = spell_book_mod.snapshot(cid)

        send_spell_book_result(
          gate,
          state.identity,
          request.request_id,
          0,
          0,
          "ok",
          0,
          0
        )

        send_spell_book_state(gate, state.identity, request.request_id, snap)

      1 ->
        with :ok <- validate_spell_program(state, request.catalog_digest, request.program),
             {:ok, spell} <-
               spell_book_mod.create(
                 cid,
                 request.name,
                 request.program,
                 request.catalog_digest
               ) do
          send_spell_book_result(
            gate,
            state.identity,
            request.request_id,
            1,
            0,
            "ok",
            spell.spell_id,
            spell.updated_at_ms
          )

          send_spell_book_state(
            gate,
            state.identity,
            request.request_id,
            spell_book_mod.snapshot(cid)
          )
        else
          {:error, reason} ->
            send_spell_book_result(
              gate,
              state.identity,
              request.request_id,
              1,
              1,
              to_string(reason),
              0,
              0
            )
        end

      2 ->
        with :ok <- validate_spell_program(state, request.catalog_digest, request.program),
             {:ok, spell} <-
               spell_book_mod.update(
                 cid,
                 request.spell_id,
                 request.name,
                 request.program,
                 request.catalog_digest
               ) do
          send_spell_book_result(
            gate,
            state.identity,
            request.request_id,
            2,
            0,
            "ok",
            spell.spell_id,
            spell.updated_at_ms
          )

          send_spell_book_state(
            gate,
            state.identity,
            request.request_id,
            spell_book_mod.snapshot(cid)
          )
        else
          {:error, reason} ->
            send_spell_book_result(
              gate,
              state.identity,
              request.request_id,
              2,
              1,
              to_string(reason),
              request.spell_id,
              0
            )
        end

      3 ->
        case spell_book_mod.delete(cid, request.spell_id) do
          :ok ->
            send_spell_book_result(
              gate,
              state.identity,
              request.request_id,
              3,
              0,
              "ok",
              request.spell_id,
              0
            )

            send_spell_book_state(
              gate,
              state.identity,
              request.request_id,
              spell_book_mod.snapshot(cid)
            )

          {:error, reason} ->
            send_spell_book_result(
              gate,
              state.identity,
              request.request_id,
              3,
              1,
              to_string(reason),
              request.spell_id,
              0
            )
        end

      4 ->
        case spell_book_mod.save_skill_bar(cid, request.skill_bar) do
          :ok ->
            send_spell_book_result(
              gate,
              state.identity,
              request.request_id,
              4,
              0,
              "ok",
              0,
              0
            )

            send_spell_book_state(
              gate,
              state.identity,
              request.request_id,
              spell_book_mod.snapshot(cid)
            )

          {:error, reason} ->
            send_spell_book_result(
              gate,
              state.identity,
              request.request_id,
              4,
              1,
              to_string(reason),
              0,
              0
            )
        end
    end

    {:ok, state}
  end

  # 只读余额取已鉴权的角色身份，不依赖移动 Ready 握手。
  def handle(
        {:voxel_production_intent, %{action: 0} = request},
        %{status: :in_scene, voxim_overlay: true, cid: cid} = state
      ) do
    send_material_balances(state, cid, request.request_id)
    {:ok, state}
  end

  # 徒手分选一份（生产 action 6，Voxim Docs/Items.md §3.2）：读条在角色 owner 里推进，回执在读条结束后才有，在独立进程里等（同信标）。
  # 提交回 0x68 accepted(seq) 并补发余额；拒绝、取消与移动打断回 0x68 rejected（reason 同工具意图的 inspect 形式），不扣料。
  def handle(
        {:voxel_production_intent, %{action: 6} = request},
        %{status: :in_scene, voxim_overlay: true} = state
      ) do
    reply_to =
      await_result(state, fn
        {:ok, seq} ->
          send_encoded(state, ResultFrame.accepted(request, seq))
          send_material_balances(state, state.cid, request.request_id)

        {:error, reason} ->
          send_encoded(state, ResultFrame.error(request, reason))
      end)

    SceneServer.Movement.Player.ore_sort(state.player, state.identity, request, reply_to)
    {:ok, state}
  end

  # 取消当前分选（生产 action 7）：打断成功回 accepted(0)（被取消的那份另回 rejected cast_cancelled），没有可取消的分选回 rejected already_released。
  def handle(
        {:voxel_production_intent, %{action: 7} = request},
        %{status: :in_scene, voxim_overlay: true} = state
      ) do
    case SceneServer.Movement.Player.cancel_sort(state.player, state.identity) do
      :ok -> reply(state, request, {:ok, 0})
      error -> reply(state, request, error)
    end

    {:ok, state}
  end

  # 角色世界意图（工具、生产 1..5、附件、prefab 放 / 拆 / 换、发布）只经 Intent.run/3，与 NPC Body 同一条裁决。
  # 回执先发：余额是另一次 World 查询，按 BalanceSeq 独立生效，不必挡在回执前面；是否补发由 Intent 的唯一规则决定。
  def handle({kind, request} = intent, %{status: :in_scene, voxim_overlay: true} = state)
      when kind in @intents do
    {result, refresh} =
      SceneServer.Movement.Intent.run(state, intent, Map.take(state, [:received_us, :clock_node]))

    reply(state, request, result)
    if match?({:ok, _}, result), do: GateServer.Telemetry.first_edit(state.cid)
    if refresh, do: send_material_balances(state, state.cid, request.request_id)

    if kind == :voxel_tool_intent and request.action == 1 and match?({:ok, _}, result) and
         beacon_tool?(state, request),
       do: send_beacon_directory(state, request.request_id)

    {:ok, state}
  end

  # 传送信标出发：读条在角色 owner 里推进，回执在读条结束后才有，在独立进程里等（同施放）；放行回 0x68 accepted(0)，
  # 拒绝与打断回 0x68 rejected（reason 同工具意图的 inspect 形式）。到达由 Voxel.Relocate 体现。
  def handle({:voxel_beacon_travel, request}, %{status: :in_scene, voxim_overlay: true} = state) do
    reply_to =
      await_result(state, fn
        {:ok, _} -> send_encoded(state, ResultFrame.accepted(request, 0))
        {:error, reason} -> send_encoded(state, ResultFrame.error(request, reason))
      end)

    SceneServer.Movement.Player.beacon_travel(state.player, state.identity, request, reply_to)
    {:ok, state}
  end

  def handle({:voxel_beacon_travel, request}, state) do
    send_encoded(state, ResultFrame.error(request, :invalid_state))
    {:ok, state}
  end

  def handle(
        {:voxel_beacon_directory_request, request},
        %{status: :in_scene, voxim_overlay: true} = state
      ) do
    send_beacon_directory(state, request.request_id)
    {:ok, state}
  end

  def handle({kind, request}, state)
      when kind in [
             :voxel_production_intent,
             :voxel_attachment_intent,
             :voxel_movable_part_intent,
             :voxel_blueprint_action_intent
           ] do
    send_encoded(state, ResultFrame.error(request, :invalid_state))
    {:ok, state}
  end

  def handle({:voxel_tool_intent, request}, state) do
    send_encoded(state, ResultFrame.error(request, :invalid_state))
    {:ok, state}
  end

  # 魔法施法意图 0x82 v2（Hello 46，无拟态 id；解码后的请求原样转给 Player / World）。先回施法者状态 0x83 v2
  # （同 request_id，带报价、实际支出与施放后能量）；建成与第 k 步中断都是已提交事务，再回 0x68 accepted
  # （result_ref = seq，reason "ok" / "interrupted_omega" / "interrupted_energy"，由 World 的 outcome 给出）；
  # 报价只回 0x83；拒绝只回 0x68 rejected（reason 同工具意图的 inspect 形式，如 ":no_target"；计价数值检查违规为
  # "rejects:<检查名,…>"，见 `ResultFrame.error/2`）。
  # 施放（action 1）与前摇控制（action 2 取消 / action 3 方向更新）均通过 `Player.cast_spell/5` 异步投递并在独立 waiter
  # 里收回复，编辑 worker 保持 FIFO 投递顺序且绝不被 Player 阻塞（避免高频 action 3 积压拖慢取消与新施法）；报价（action 0）同步回复。
  def handle(
        {:voxel_spell_intent, %{action: action} = request},
        %{status: :in_scene, voxim_overlay: true} = state
      )
      when action in [1, 2, 3] do
    reply_to = await_result(state, &reply_spell_result(&1, request, state))

    SceneServer.Movement.Player.cast_spell(
      state.player,
      state.identity,
      request,
      spell_ingress(state),
      reply_to
    )

    {:ok, state}
  end

  def handle({:voxel_spell_intent, request}, %{status: :in_scene, voxim_overlay: true} = state) do
    reply_spell(request, state)
    {:ok, state}
  end

  def handle({:voxel_spell_intent, request}, state) do
    send_encoded(state, ResultFrame.error(request, :invalid_state))
    {:ok, state}
  end

  # 魔法增量 1：QUIC 连接接纳 0x76 后经编辑 worker 下发一次施法者状态（与后续施法回执同一 FIFO）。
  def handle(
        {:voxel_caster_state_request, request},
        %{status: :in_scene, voxim_overlay: true} = state
      ) do
    case send_caster_state(state, request.request_id) do
      {:ok, _caster} -> {:ok, state}
      {:error, _reason} = error -> error
    end
  end

  def handle({:voxel_prefab_publish_v1, _}, state) do
    result_error(state, :invalid_state, 0)
    {:ok, state}
  end

  def handle({kind, _}, state)
      when kind in [:voxel_prefab_place_v1, :voxel_prefab_remove_v1, :voxel_prefab_replace_v1] do
    result_error(state, :invalid_state, 0)
    {:ok, state}
  end

  # 原始编辑（0x70 / 0x78）以会话的角色身份交给 World；能否执行只由 `VoxelRegion.Access` 判定
  # （当前策略：原始编辑只给运维与创世 NPC，玩家角色一律回 `forbidden`），Gate 不持有任何权限规则。
  def handle(
        {:voxel_batch_edit_intent, request},
        %{status: :in_scene, voxim_overlay: true} = state
      ) do
    case VoxelRegion.World.apply_edits(state.world_ref, {:character, state.cid}, request.edits) do
      {:ok, seq} ->
        send_encoded(state, ResultFrame.accepted(request, seq))

      {:error, reason} ->
        send_encoded(state, ResultFrame.error(request, reason))
    end

    {:ok, state}
  end

  def handle({:voxel_batch_edit_intent, _request}, state) do
    result_error(state, :invalid_state, 0)
    {:ok, state}
  end

  def handle({:voxel_edit_intent, request}, %{status: :in_scene, voxim_overlay: true} = state) do
    [coord] = voxim_edit_coords({:voxel_edit_intent, request})

    case MmoContracts.VoxelMaterialCatalog.valid_id?(request.material_id) &&
           VoxelRegion.World.apply_edit(
             state.world_ref,
             {:character, state.cid},
             coord,
             request.material_id
           ) do
      {:ok, seq} ->
        send_encoded(state, ResultFrame.accepted(request, seq))

      {:error, reason} ->
        send_encoded(state, ResultFrame.error(request, reason))

      false ->
        send_encoded(state, ResultFrame.error(request, :invalid_material))
    end

    {:ok, state}
  end

  def handle(message, state) do
    tag = if is_tuple(message) and tuple_size(message) > 0, do: elem(message, 0), else: message
    Logger.warning("Unhandled message: #{inspect(tag)}")
    result_error(state, :unknown_message, 0)
    {:ok, state}
  end

  # ── 内部辅助 ──

  defp craft_reply(state, request, outcome) do
    {gate, _} = state.sink.ref
    world_mod = Map.get(state, :world_mod, VoxelRegion.World)
    cid = state.cid

    reply =
      case outcome do
        {:ok, res} ->
          %MmoContracts.Session.ItemActionResult{
            identity: state.identity,
            request_id: request.request_id,
            ok: 1,
            reason: "ok",
            item_id: res.item_id,
            name: res.name,
            count: res.count,
            world_seq: res.seq
          }

        {:error, reason} ->
          %MmoContracts.Session.ItemActionResult{
            identity: state.identity,
            request_id: request.request_id,
            ok: 0,
            reason: format_gameplay_reason(reason),
            item_id: request.item_id,
            name: "",
            count: 0,
            world_seq: 0
          }
      end

    Sink.reliable(gate, state.identity, :control, reply)

    if reply.ok == 1 do
      rows = world_mod.item_balances(state.world_ref, cid)
      push_item_inventory(state, gate, state.identity, cid, request.request_id, rows)

      for balance <- world_mod.material_balances(state.world_ref, cid) do
        send_encoded(
          state,
          {:voxel_material_balance, Map.put(balance, :request_id, request.request_id)}
        )
      end
    end

    emit(state, "gameplay.item_craft", %{
      cid: cid,
      request_id: request.request_id,
      item_id: request.item_id,
      ok: reply.ok,
      reason: reply.reason
    })

    {:ok, state}
  end

  defp send_encoded(state, message), do: Sink.send_encoded(state.sink, message)

  # 读条与施法前摇类意图的结果在计时结束后才有：独立进程等 Player 的唯一回复（`{:ok, _} | {:error, reason}`），
  # 编辑 worker 不被占住；Player 先退出按 invalid_session 处理。返回交给 Player 的 `{waiter, ref}`。
  defp await_result(state, on_result) do
    ref = make_ref()

    waiter =
      spawn(fn ->
        monitor = Process.monitor(state.player)

        receive do
          {^ref, result} ->
            Process.demonitor(monitor, [:flush])
            on_result.(result)

          {:DOWN, ^monitor, :process, _, _} ->
            on_result.({:error, :invalid_session})
        end
      end)

    {waiter, ref}
  end

  # Intent 结果 → 玩家帧：身体回执走 control 流 ToolState；工具探测命中回 0x7E；
  # 发布（id 即字节 sha256，客户端自行计算）回 accepted(0)；事务回 accepted(seq)；拒绝回 0x68 error。
  defp reply(state, request, {:body, receipt}) do
    {gate, _edit_ref} = state.sink.ref

    Sink.reliable(
      gate,
      state.identity,
      :control,
      SceneServer.Movement.ToolAction.message(receipt, state.identity, request.request_id)
    )
  end

  defp reply(state, request, {:area, seq, receipts}) do
    Enum.each(receipts, &reply(state, request, {:body, &1}))
    send_encoded(state, ResultFrame.accepted(request, seq))
  end

  defp reply(state, _request, {:ok, %{} = target}),
    do: send_encoded(state, {:voxel_property_state, target})

  defp reply(state, request, {:ok, id}) when is_binary(id),
    do: send_encoded(state, ResultFrame.accepted(request, 0))

  defp reply(state, request, {:ok, seq}),
    do: send_encoded(state, ResultFrame.accepted(request, seq))

  defp reply(state, request, {:error, reason}),
    do: send_encoded(state, ResultFrame.error(request, reason))

  defp reply_spell(request, state) do
    result =
      SceneServer.Movement.Player.spell(
        state.player,
        state.identity,
        request,
        spell_ingress(state)
      )

    reply_spell_result(result, request, state)
  end

  defp reply_spell_result(result, request, state) do
    case result do
      {:ok, :controlled} ->
        :ok

      {:ok, _reply} ->
        # 成功状态与施放回执已由 World 的同一出口排入连接；此调用回复不再重复下发。
        :ok

      {:error, reason} ->
        send_encoded(state, ResultFrame.error(request, reason))
    end
  end

  defp emit(state, event, fields), do: Sink.emit(state.sink, event, fields)

  @doc """
  通用 `Result(error)` 回执。

  除 dispatch 自身外，连接进程在**进入状态机之前**的失败点（如 codec 解码拒绝）也用它，
  保证任何被拒的上行都有一帧可诊断回执，不让客户端悬等。
  """
  @spec result_error(state(), term(), non_neg_integer()) :: :ok
  def result_error(state, reason, request_id) do
    Logger.debug("Sending generic result error: #{inspect(reason)}")

    emit(state, "send_result_error", %{
      connection_pid: self(),
      request_id: request_id,
      reason: reason
    })

    send_encoded(state, {:result, :error, request_id})
  end

  defp send_caster_state(state, request_id) do
    {gate, _edit_ref} = state.sink.ref

    world = Map.get(state, :world_mod, VoxelRegion.World)

    # 刷新可能开户，超时不能推断未提交，也不能换身份重投。
    try do
      world.send_caster_state(state.world_ref, state.cid, request_id, {gate, state.identity})
    catch
      :exit, {:timeout, _} -> {:error, :world_timeout}
      :exit, {reason, {GenServer, :call, _}} -> {:error, {:world_unavailable, reason}}
      :exit, reason -> {:error, {:world_unavailable, reason}}
    end
  end

  defp spell_ingress(state),
    do: Map.put(Map.take(state, [:received_us, :clock_node]), :caster_recipient, state.sink.ref)

  defp beacon_tool?(state, request) do
    match?(
      {:ok, %{"action" => "beacon.use"}},
      VoxelRegion.World.tool_definition(state.world_ref, request.tool_id)
    )
  end

  defp send_beacon_directory(state, request_id) do
    mmo_world? =
      case Map.get(state, :world_profile) do
        nil -> true
        %MmoContracts.WorldProfile{kind: :mmo} -> true
        _ -> false
      end

    entries =
      if mmo_world? do
        case WorldServer.FloatingIsland.active() do
          nil -> VoxelRegion.World.beacon_directory(state.world_ref, state.cid)
          pid -> WorldServer.FloatingIsland.merged_wire_beacon_directory(pid, state.cid)
        end
      else
        VoxelRegion.World.beacon_directory(state.world_ref, state.cid)
      end

    send_encoded(state, {:voxel_beacon_directory, %{request_id: request_id, entries: entries}})
  end

  defp send_material_balances(state, cid, request_id) do
    for balance <- VoxelRegion.World.material_balances(state.world_ref, cid) do
      send_encoded(state, {:voxel_material_balance, Map.put(balance, :request_id, request_id)})
    end
  end

  defp read_wallet(%{economy_wallet_reader: reader}, cid) when is_function(reader, 1),
    do: reader.(cid)

  defp read_wallet(%{economy: mod}, cid) when is_atom(mod),
    do: mod.wallet_state(cid)

  defp read_wallet(_state, cid),
    do: DataService.Economy.wallet_state(cid)

  defp send_trade_result(gate, identity, request_id, trade_id, status, reason, world_seq) do
    Sink.reliable(gate, identity, :control, %MmoContracts.Session.TradeResult{
      identity: identity,
      request_id: request_id,
      trade_id: trade_id,
      status: status,
      reason: reason,
      world_seq: world_seq
    })
  end

  defp execute_trade_settlement(state, plan) do
    request = Map.put(plan, :world_ref, Map.get(state, :world_ref))

    try do
      case state do
        %{economy_settler: settler} when is_function(settler, 1) -> settler.(request)
        %{economy_settler: mod} when is_atom(mod) and not is_nil(mod) -> mod.settle(request)
        _ -> CharacterServer.Economy.settle(request)
      end
    catch
      :exit, reason ->
        Logger.warning(
          "trade_settlement_exit settlement_id=#{plan.settlement_id} reason=#{inspect(reason)}"
        )

        {:error, :settlement_pending}
    end
  end

  defp notify_trade_settlement_finished(state, plan, settle_result) do
    try do
      state.scene.finish_trade_settlement(
        state.scene_ref,
        plan.trade_id,
        plan.revision,
        settle_result
      )
    catch
      :exit, reason ->
        Logger.warning(
          "trade_finish_notify_failed trade_id=#{plan.trade_id} reason=#{inspect(reason)}"
        )

        :ok
    end
  end

  defp push_post_trade_balances(state, plan, request_id) do
    kinds = MapSet.new(plan.transfers, &elem(&1.asset, 0))
    world_mod = Map.get(state, :world_mod, VoxelRegion.World)

    for %{identity: peer_identity, cid: peer_cid, gate: peer_gate} <- Map.get(plan, :peers, []),
        is_pid(peer_gate) do
      %{balance: balance, revision: revision} = read_wallet(state, peer_cid)

      Sink.reliable(peer_gate, peer_identity, :control, %MmoContracts.Session.WalletState{
        identity: peer_identity,
        balance: balance,
        revision: revision
      })

      if :material in kinds do
        peer_sink = Sink.quic(peer_gate, peer_identity)

        for balance_row <- world_mod.material_balances(state.world_ref, peer_cid) do
          Sink.send_encoded(
            peer_sink,
            {:voxel_material_balance, Map.put(balance_row, :request_id, request_id)}
          )
        end
      end

      if :item in kinds do
        push_item_inventory(state, peer_gate, peer_identity, peer_cid, request_id)
      end
    end

    :ok
  end

  defp push_item_inventory(state, gate, identity, cid, request_id) do
    world = Map.get(state, :world_mod, VoxelRegion.World)

    push_item_inventory(
      state,
      gate,
      identity,
      cid,
      request_id,
      world.item_balances(state.world_ref, cid)
    )
  end

  defp push_item_inventory(state, gate, identity, cid, request_id, result) do
    case result do
      {:error, reason} ->
        emit(state, "gameplay.item_inventory_failed", %{
          cid: cid,
          request_id: request_id,
          reason: reason
        })

        Sink.reliable(gate, identity, :control, %MmoContracts.Session.ItemActionResult{
          identity: identity,
          request_id: request_id,
          ok: 0,
          reason: format_gameplay_reason(reason),
          item_id: 0,
          name: "",
          count: 0,
          world_seq: 0
        })

      rows ->
        emit(state, "gameplay.item_inventory", %{cid: cid, request_id: request_id})
        send_item_inventory(rows, gate, identity, request_id)
    end
  end

  defp send_item_inventory(rows, gate, identity, request_id) do
    entries =
      Enum.map(rows, fn row ->
        %MmoContracts.Session.ItemStackEntry{
          item_id: row.item_id,
          slots_text: MmoContracts.Items.encode_slots(row.slots),
          count: row.count,
          name: row.name,
          power: row.stats.power
        }
      end)

    Sink.reliable(gate, identity, :control, %MmoContracts.Session.ItemInventoryState{
      identity: identity,
      request_id: request_id,
      items: entries
    })
  end

  defp resolve_actor_context(%{actor_context_reader: reader} = state)
       when is_function(reader, 1),
       do: reader.(state)

  defp resolve_actor_context(%{player: player, identity: identity})
       when is_pid(player) do
    try do
      SceneServer.Movement.Player.tool_context(player, identity)
    catch
      :exit, _ -> {:error, :player_unavailable}
    end
  end

  defp resolve_actor_context(_), do: {:error, :player_unavailable}

  # QUIC 路由提供主世界引用；岛上操作按角色确认位置与当前锚点计算，不取请求自报域。
  defp sovereignty_route(state, action) do
    opts = [world_ref: Map.get(state, :world_ref), world_id: Map.get(state, :world_id, "qinglan")]

    island =
      if action in [3, 6, 7, 8, 9] and not Map.has_key?(state, :world_id),
        do: WorldServer.FloatingIsland.active()

    if island do
      with {:ok, %{position: pos}} <- resolve_actor_context(state) do
        %{island: spec, active_anchor: anchor, island_world: world} =
          WorldServer.FloatingIsland.routing_info(island)

        case MmoContracts.FloatingIsland.domain_transition("main", pos, {0, 0, 0}, spec, anchor) do
          :stay -> {:ok, opts}
          {:transfer, %{to_world: id}} -> {:ok, [world_id: id, world_ref: world]}
        end
      end
    else
      {:ok, opts}
    end
  catch
    :exit, _ -> {:error, :world_not_running}
  end

  defp sovereignty_view_opts(%{action: code, param_a: x, param_b: z}, res)
       when code in [3, 6, 9] do
    {zx, zz} = MmoContracts.Sovereignty.cell_of(x, z)
    opts = [zone_x: zx, zone_z: zz]
    if code == 9, do: Keyword.put(opts, :focus_hub_id, res.target_id), else: opts
  end

  defp sovereignty_view_opts(%{action: code, param_a: x, param_b: z}, _) when code in [7, 8],
    do: [zone_x: x, zone_z: z]

  defp sovereignty_view_opts(_, _), do: []

  # 扣件成功后的身体交付由持久化收据保障，超时与调用者退出均不长期占用资格。
  defp use_reserved(s, world, request, slots, spec, token) do
    with {:ok, receipt} <-
           world.consume_item(
             s.world_ref,
             s.cid,
             request.item_id,
             slots,
             {:reserved, spec, token}
           ) do
      Player.commit_consumable(s.player, token, receipt)
    end
  catch
    :exit, {:timeout, _} -> {:error, :consume_timeout}
    :exit, {:noproc, _} -> {:error, :world_unavailable}
  after
    Player.release_consumable_reservation(s.player, token)
  end

  defp send_sheet(gate, identity, request_id, sheet, reason) do
    entries = Enum.map(sheet.slots, &struct(MmoContracts.Session.EquipmentSlotEntry, &1))
    packet = struct(MmoContracts.Session.EquipmentState, sheet)

    reply = %{
      packet
      | identity: identity,
        request_id: request_id,
        ok: if(reason == :ok, do: 1, else: 0),
        reason: format_gameplay_reason(reason),
        slots: entries
    }

    Sink.reliable(gate, identity, :control, reply)
  end

  defp equipment_action(world, ref, cid, %{action: 1} = req) do
    with {:ok, slots} <- MmoContracts.Items.decode_slots(req.slots_text) do
      world.equip_item(ref, cid, MmoContracts.Equipment.slot(req.slot), req.item_id, slots)
    end
  end

  defp equipment_action(world, ref, cid, %{action: 2, slot: slot}),
    do: world.unequip_item(ref, cid, MmoContracts.Equipment.slot(slot))

  defp equipment_action(world, ref, cid, %{action: 3}), do: world.unequip_all(ref, cid)

  defp format_gameplay_reason({:voxel_anchor_failed, reason}) when is_atom(reason),
    do: "voxel_anchor_failed:#{reason}"

  defp format_gameplay_reason({:voxel_anchor_failed, {:outcome_unknown, _}}),
    do: "voxel_anchor_failed:outcome_unknown"

  defp format_gameplay_reason({:voxel_anchor_failed, _}), do: "voxel_anchor_failed"

  defp format_gameplay_reason({:station_too_cold, cur_k, min_k}) do
    cur_c = round(cur_k - 273.15)
    min_c = round(min_k - 273.15)
    "station_too_cold:#{cur_c}C/#{min_c}C"
  end

  defp format_gameplay_reason(reason) when is_atom(reason), do: Atom.to_string(reason)

  defp format_gameplay_reason(reason) do
    Logger.error("gameplay_action_failed reason=#{inspect(reason)}")
    "internal_error"
  end

  defp creative_action(state, %{action: action, target_id: target} = request)
       when action in 4..6 do
    with {id, ""} when id > 0 <- Integer.parse(target),
         true <- Integer.to_string(id) == target do
      spell_action(state, request, id)
    else
      _ -> {:error, :not_found}
    end
  end

  defp creative_action(state, %{target_id: hex} = request) do
    with true <- byte_size(hex) == 64,
         {:ok, id} <- Base.decode16(hex, case: :lower) do
      prefab_action(state, request, id)
    else
      _ -> {:error, :invalid_prefab_id}
    end
  end

  defp spell_action(state, %{action: 5, target_cid: 0, spell_name: ""} = r, id) do
    with {:ok, row} <-
           CharacterServer.CreativeTrade.set_spell_listing(state.cid, id, r.mode == 1, r.price) do
      {:ok, r.mode, row.sale_price, false, 0}
    end
  end

  defp spell_action(_, %{action: 6, mode: 0, price: 0, spell_name: "", target_cid: seller}, id) do
    with {:ok, row} <- CharacterServer.CreativeTrade.spell_listing(seller, id) do
      {:ok, if(row.listed_for_sale, do: 1, else: 0), row.sale_price, false, 0}
    end
  end

  defp spell_action(state, %{action: 4} = r, id) do
    identity = state.identity

    key =
      "spell:#{identity.scene_id}:#{state.cid}:#{identity.session_epoch}:#{identity.scene_epoch}:#{r.request_id}"

    world = Map.get(state, :world_mod, VoxelRegion.World)
    digest = state.world_ref && world.magic_digest(state.world_ref)

    with {:ok, row} <-
           CharacterServer.CreativeTrade.buy_spell_recipe(state.cid, r.target_cid, id, r.price,
             purchase_id: key,
             expected_digest: digest,
             spell_name: r.spell_name
           ) do
      {:ok, 1, row.price, true, row.new_spell_id}
    end
  end

  defp spell_action(_, _, _), do: {:error, :invalid_request}

  defp prefab_action(state, %{action: 1} = request, id) do
    mode = if request.mode == 1, do: :licensed_royalty, else: :public_free

    with {:ok, actor} <- resolve_actor_context(state),
         {:ok, _} <-
           VoxelRegion.World.set_prefab_license(state.world_ref, actor, id, mode, request.price) do
      {:ok, request.mode, if(request.mode == 1, do: request.price, else: 0), true, 0}
    end
  end

  defp prefab_action(state, %{action: 2} = request, id) do
    identity = state.identity
    key = "#{identity.session_epoch}:#{identity.scene_epoch}:#{request.request_id}"

    with {:ok, result} <-
           CharacterServer.CreativeTrade.buy_prefab_license(state.cid, id,
             scene_id: identity.scene_id,
             purchase_id: key,
             expected_price: request.price
           ) do
      {:ok, 1, result.price, true, 0}
    end
  end

  defp prefab_action(state, %{action: 3}, id) do
    with %{mode: mode, price: price, licensed: licensed} <-
           VoxelRegion.World.prefab_license_status(state.world_ref, id, state.cid) do
      {:ok, if(mode == :licensed_royalty, do: 1, else: 0), price, licensed, 0}
    end
  end

  defp creative_error(identity, request, reason) do
    %MmoContracts.Session.CreativeLicenseResult{
      identity: identity,
      request_id: request.request_id,
      action: request.action,
      ok: 0,
      reason: format_gameplay_reason(reason),
      target_id: request.target_id,
      mode: request.mode,
      price: request.price,
      licensed: 0,
      new_spell_id: 0
    }
  end

  defp directory_context(state) do
    [
      scene_id: state.identity.scene_id,
      scene_ref: Map.get(state, :scene_ref),
      scene_mod: Map.get(state, :scene) || SceneServer.Movement.Scene,
      world_ref: Map.get(state, :world_ref),
      world_mod: Map.get(state, :world_mod, VoxelRegion.World)
    ]
  end

  defp service_context_opts(state) do
    opts = directory_context(state)
    scene = opts[:scene_mod]
    ref = opts[:scene_ref]

    if is_nil(ref) do
      {:ok, WorldServer.ServiceDirectory.proximity_opts(opts)}
    else
      case scene.player_position(ref, state.identity) do
        {:ok, {_, _, _} = pos} ->
          {:ok, WorldServer.ServiceDirectory.proximity_opts([position: pos] ++ opts)}

        reason ->
          position_failed(state, reason)
      end
    end
  catch
    :exit, reason -> position_failed(state, reason)
  end

  defp position_failed(state, reason) do
    Logger.warning(
      "service_position_failed cid=#{state.cid} scene=#{state.identity.scene_id} reason=#{inspect(reason)}"
    )

    {:error, :position_unavailable}
  end

  defp send_market_view(gate, identity, request_id, view) do
    Sink.reliable(gate, identity, :control, %MmoContracts.Session.MarketView{
      identity: identity,
      request_id: request_id,
      hub_id: view.hub_id,
      buy_orders: Enum.map(view.buy_orders, &to_wire_order/1),
      sell_orders: Enum.map(view.sell_orders, &to_wire_order/1),
      my_orders: Enum.map(view.my_orders, &to_wire_order/1),
      deliveries: Enum.map(view.deliveries, &to_wire_delivery/1),
      broker_fee_bps: view.broker_fee_bps,
      sales_tax_bps: view.sales_tax_bps
    })
  end

  defp send_market_result(
         gate,
         identity,
         request_id,
         status,
         reason,
         order_id,
         filled_qty,
         balance,
         world_seq \\ 0
       ) do
    Sink.reliable(gate, identity, :control, %MmoContracts.Session.MarketResult{
      identity: identity,
      request_id: request_id,
      status: status,
      reason: reason,
      order_id: order_id,
      filled_qty: filled_qty,
      balance: balance,
      world_seq: world_seq
    })
  end

  defp to_wire_order(order) do
    %MmoContracts.Session.MarketOrderEntry{
      order_id: order.order_id,
      side: if(order.side in ["buy", :buy, 1], do: 1, else: 2),
      asset_kind: order.asset_kind,
      asset_id: order.asset_id,
      unit_pack: order.unit_pack,
      unit_price: order.unit_price,
      qty_remaining: order.qty_remaining,
      owner_kind: if(order.owner_kind in ["npc_seed", :npc_seed, 2], do: 2, else: 1),
      expires_at_ms:
        case Map.get(order, :expires_at) do
          %DateTime{} = dt -> DateTime.to_unix(dt, :millisecond)
          ms when is_integer(ms) -> ms
          _ -> 0
        end
    }
  end

  defp to_wire_delivery(d) do
    source_code =
      case d.source_kind do
        s when s in ["buy_fill", :buy_fill, 1] -> 1
        s when s in ["sell_cancel", :sell_cancel, 2] -> 2
        s when s in ["sell_expired", :sell_expired, 3] -> 3
        s when s in ["sell_refund", :sell_refund, 4] -> 4
        s when s in ["contract_offer", :contract_offer, 5] -> 5
        s when s in ["contract_ask", :contract_ask, 6] -> 6
        s when s in ["contract_refund", :contract_refund, 7] -> 7
        _ -> 4
      end

    %MmoContracts.Session.MarketDeliveryEntry{
      delivery_id: d.delivery_id,
      asset_kind: d.asset_kind,
      asset_id: d.asset_id,
      amount: d.amount,
      source_kind: source_code
    }
  end

  defp send_contract_view(gate, identity, request_id, view) do
    Sink.reliable(gate, identity, :control, %MmoContracts.Session.ContractView{
      identity: identity,
      request_id: request_id,
      hub_id: view.hub_id,
      reputation_score: view.reputation_score,
      standing_tier: view.standing_tier_code,
      broker_fee_bps: view.broker_fee_bps,
      sales_tax_bps: view.sales_tax_bps,
      guild_tax_bps: view.guild_tax_bps,
      hub_org_share_bps: view.hub_org_share_bps,
      hub_org_balance: view.hub_org_balance,
      guild_org_balance: view.guild_org_balance,
      contracts: Enum.map(view.contracts, &to_wire_contract/1)
    })
  end

  defp send_contract_result(
         gate,
         identity,
         request_id,
         status,
         reason,
         contract_id,
         balance,
         world_seq
       ) do
    Sink.reliable(gate, identity, :control, %MmoContracts.Session.ContractResult{
      identity: identity,
      request_id: request_id,
      status: status,
      reason: reason,
      contract_id: contract_id,
      balance: balance,
      world_seq: world_seq
    })
  end

  defp to_wire_contract(c) do
    status_code =
      case c.status do
        s when s in ["open", :open, 1] -> 1
        s when s in ["completed", :completed, 2] -> 2
        s when s in ["cancelled", :cancelled, 3] -> 3
        s when s in ["expired", :expired, 4] -> 4
        _ -> 1
      end

    %MmoContracts.Session.ContractEntry{
      contract_id: c.contract_id,
      status: status_code,
      issuer_cid: c.issuer_cid,
      issuer_name: Map.get(c, :issuer_name, ""),
      assignee_cid: c.assignee_cid || 0,
      offer_currency: c.offer_currency,
      ask_currency: c.ask_currency,
      offer_assets: Enum.map(c.offer_assets, &to_wire_contract_asset/1),
      ask_assets: Enum.map(c.ask_assets, &to_wire_contract_asset/1),
      expires_at_ms:
        case Map.get(c, :expires_at) do
          %DateTime{} = dt -> DateTime.to_unix(dt, :millisecond)
          ms when is_integer(ms) -> ms
          _ -> 0
        end
    }
  end

  defp to_wire_contract_asset(%{kind: kind, id: id, amount: amount}) do
    %MmoContracts.Session.TradeAsset{kind: kind, id: id, amount: amount}
  end

  defp validate_spell_program(%{world_ref: nil}, _catalog_digest, _program),
    do: {:error, :magic_unavailable}

  defp validate_spell_program(state, catalog_digest, program) do
    world_mod = Map.get(state, :world_mod, VoxelRegion.World)
    world_mod.validate_spell_program(state.world_ref, catalog_digest, program)
  end

  defp send_spell_book_state(gate, identity, request_id, snap) do
    has_skill_bar = if snap.has_skill_bar in [true, 1], do: 1, else: 0

    skill_bar =
      if has_skill_bar == 1,
        do: Enum.map(snap.skill_bar, &to_wire_skill_bar_slot/1),
        else: []

    Sink.reliable(gate, identity, :control, %MmoContracts.Session.SpellBookState{
      identity: identity,
      request_id: request_id,
      max_spells: snap.max_spells,
      spells: Enum.map(snap.spells, &to_wire_spell_entry/1),
      has_skill_bar: has_skill_bar,
      skill_bar: skill_bar
    })
  end

  defp send_spell_book_result(
         gate,
         identity,
         request_id,
         action,
         status,
         reason,
         spell_id,
         updated_at_ms
       ) do
    Sink.reliable(gate, identity, :control, %MmoContracts.Session.SpellBookResult{
      identity: identity,
      request_id: request_id,
      action: action,
      status: status,
      reason: reason,
      spell_id: spell_id,
      updated_at_ms: updated_at_ms
    })
  end

  defp to_wire_spell_entry(%MmoContracts.Session.SpellEntry{} = entry), do: entry

  defp to_wire_spell_entry(entry) do
    %MmoContracts.Session.SpellEntry{
      spell_id: entry.spell_id,
      name: entry.name,
      program: entry.program,
      catalog_digest: entry.catalog_digest,
      updated_at_ms: entry.updated_at_ms
    }
  end

  defp to_wire_skill_bar_slot(%MmoContracts.Session.SkillBarSlot{} = slot), do: slot

  defp to_wire_skill_bar_slot(slot) do
    %MmoContracts.Session.SkillBarSlot{
      kind: slot.kind,
      tool_id: slot.tool_id,
      spell_id: slot.spell_id,
      preset_id: slot.preset_id
    }
  end

  defp send_org_view(state, request_id) do
    case OrgWire.query_snapshot(state.cid) do
      {:ok, view} ->
        {gate, _} = state.sink.ref

        message =
          struct!(OrgView, Map.merge(view, %{identity: state.identity, request_id: request_id}))

        Sink.reliable(gate, state.identity, :control, message)

      {:error, reason} ->
        send_org_result(state, request_id, 0, reason, 0, 0)
    end
  end

  defp send_org_result(state, request_id, action, reason, target, balance) do
    {gate, _} = state.sink.ref

    Sink.reliable(gate, state.identity, :control, %OrgResult{
      identity: state.identity,
      request_id: request_id,
      ok: if(reason == :ok, do: 1, else: 0),
      action: action,
      reason: format_gameplay_reason(reason),
      target_id: target,
      balance: balance
    })
  end

  defp send_sovereignty_view(gate, identity, request_id, view) do
    zones =
      Enum.map(Map.get(view, :zones, []), fn z ->
        %MmoContracts.Session.SovereigntyZoneEntry{
          zx: z.zx,
          zz: z.zz,
          zone_id: z.zone_id,
          security_tier: z.security_tier,
          sovereign_id: z.sovereign_id,
          tax_bps: z.tax_bps,
          name: z.name,
          sovereign_name: z.sovereign_name
        }
      end)

    hubs =
      Enum.map(Map.get(view, :hubs, []), fn h ->
        %MmoContracts.Session.SovereigntyHubEntry{
          hub_id: h.hub_id,
          zone_id: h.zone_id,
          zone_name: h.zone_name,
          alliance_id: h.alliance_id,
          alliance_name: h.alliance_name,
          state: h.state,
          fuel_units: h.fuel_units,
          base_hourly_fuel: h.base_hourly_fuel,
          effective_hourly_fuel: h.effective_hourly_fuel,
          alliance_hub_count: h.alliance_hub_count,
          vuln_start_utc: h.vuln_start_utc,
          vuln_end_utc: h.vuln_end_utc,
          anchor_x: h.anchor_x,
          anchor_z: h.anchor_z,
          can_manage: h.can_manage,
          can_contest: h.can_contest,
          next_transition_text: h.next_transition_text
        }
      end)

    wars =
      Enum.map(Map.get(view, :wars, []), fn w ->
        %MmoContracts.Session.GuildWarEntry{
          war_id: w.war_id,
          attacker_org_id: w.attacker_org_id,
          defender_org_id: w.defender_org_id,
          attacker_name: w.attacker_name,
          defender_name: w.defender_name,
          state: w.state,
          weekly_fee: w.weekly_fee,
          locked_hostile: w.locked_hostile,
          can_renew: w.can_renew,
          phase_timer_text: w.phase_timer_text
        }
      end)

    frozen_plots =
      Enum.map(Map.get(view, :frozen_plots, []), fn f ->
        %MmoContracts.Session.FrozenPlotEntry{
          grace_id: f.grace_id,
          zone_name: f.zone_name,
          holder_label: f.holder_label,
          bounds_text: f.bounds_text,
          grace_remaining_hours: f.grace_remaining_hours,
          can_evacuate: f.can_evacuate
        }
      end)

    vaults =
      Enum.map(Map.get(view, :vaults, []), fn pv ->
        %MmoContracts.Session.PlotVaultEntry{
          vault_id: pv.vault_id,
          zone_name: pv.zone_name,
          label: pv.label,
          block_count: pv.block_count,
          payload_bytes: pv.payload_bytes,
          reason_text: pv.reason_text
        }
      end)

    Sink.reliable(gate, identity, :control, %MmoContracts.Session.SovereigntyView{
      identity: identity,
      request_id: request_id,
      world_id: Map.get(view, :world_id, "qinglan"),
      actor_chain_text: Map.get(view, :actor_chain_text, ""),
      can_declare_war: Map.get(view, :can_declare_war, 0),
      current_utc_hour: Map.get(view, :current_utc_hour, 0),
      zones: zones,
      hubs: hubs,
      wars: wars,
      frozen_plots: frozen_plots,
      vaults: vaults
    })
  end

  defp send_order_board_view(gate, identity, request_id, view) do
    with :ok <- MmoContracts.Services.check_reputation(view.reputation) do
      emit_order_board_view(gate, identity, request_id, view)
      :ok
    end
  end

  defp emit_order_board_view(gate, identity, request_id, view) do
    commissions =
      view
      |> Map.get(:commissions, [])
      |> Enum.map(fn c ->
        %MmoContracts.Session.OrderCommissionEntry{
          commission_key: c.commission_key,
          title: c.title,
          region_name: Map.get(c, :region_name, ""),
          issuer_name: Map.get(c, :issuer_name, ""),
          description: Map.get(c, :description, ""),
          min_rank: c.min_rank,
          gross_bounty: c.gross_bounty,
          service_fee_bps: c.service_fee_bps,
          reputation_reward: c.reputation_reward,
          party_shared_rep: if(Map.get(c, :party_shared_rep) in [true, 1], do: 1, else: 0),
          accepted: if(Map.get(c, :accepted) in [true, 1], do: 1, else: 0),
          ready_to_turn_in: if(Map.get(c, :ready_to_turn_in) in [true, 1], do: 1, else: 0),
          objectives_text: Map.get(c, :objectives_text, "")
        }
      end)

    Sink.reliable(gate, identity, :control, %MmoContracts.Session.OrderBoardView{
      identity: identity,
      request_id: request_id,
      order_id: Map.get(view, :order_id, 0),
      order_name: Map.get(view, :order_name, ""),
      character_name: Map.get(view, :character_name, ""),
      political_chain: Map.get(view, :political_chain, ""),
      registered: if(Map.get(view, :registered) in [true, 1], do: 1, else: 0),
      rank: Map.get(view, :rank, 0),
      reputation: Map.get(view, :reputation, 0),
      suspended: if(Map.get(view, :suspended) in [true, 1], do: 1, else: 0),
      in_enclave: if(Map.get(view, :in_enclave) in [true, 1], do: 1, else: 0),
      enclave_name: Map.get(view, :enclave_name, ""),
      commissions: commissions
    })
  end
end
