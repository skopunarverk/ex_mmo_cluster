defmodule VoxelRegion.World.Tools do
  @moduledoc """
  全局系统功能：工具意图：目标判定、攻击与采掘、开关、燃烧操作、拆解与破坏的几何后果。

  由 `VoxelRegion.World` 拆出的状态函数：输入与返回都是 World 状态，真值归属与调用时机仍由 World 决定。
  """
  alias VoxelRegion.Attachments
  require Logger
  alias VoxelRegion.Damage
  alias VoxelRegion.Prefab
  alias VoxelRegion.{Combustion, MechanismVector, Phase}
  alias VoxelRegion.World.Thermal
  import VoxelRegion.World.Canonical

  alias VoxelRegion.World.{
    Observation,
    Log,
    Edits,
    Prefabs,
    Production,
    Phases,
    AttachmentOps,
    Claims
  }

  @micro VoxelRegion.Spatial.micro_resolution()

  # 粒度 3（附件槽位）：按 slot 校验附件身份与材质，经 AttachmentOps.attachment_reach 判定射程（B1 附件目标）。
  def tool_target(state, actor, %{granularity: 3, owner: {id, address}} = r, tool)
      when address in 0..5 do
    slot = {div(address, 3), rem(address, 3), r.micro}

    case Map.get(state.attachments, slot) do
      {^id, material} when material == r.material and id == r.incarnation ->
        reach = %{action: 1, size: 1, kind: elem(slot, 0), axis: elem(slot, 1), anchor: r.micro}

        case AttachmentOps.attachment_reach(state, actor, reach, tool) do
          :ok -> {:ok, Observation.attachment_identity(slot, {id, material}), state}
          {:error, reason} -> {:error, reason, state}
        end

      _ ->
        {:error, :stale_target, state}
    end
  end

  def tool_target(state, _actor, %{granularity: 3}, _tool),
    do: {:error, :invalid_attachment, state}

  def tool_target(state, actor, r, tool) do
    at = fn micro, s ->
      {target, s} = target_at(micro, s)

      cond do
        target == nil ->
          {nil, s}

        Phase.liquid?(target.material) and r.material != target.material and
            tool["action"] not in ["phase.cool", "phase.heat", "liquid.scoop"] ->
          {nil, s}

        finite_target?(s, target) and Map.has_key?(s.liquid_units, Damage.macro(target)) and
            not finite_phase_ray?(
              actor.eye,
              r.direction,
              tool["range_macro"],
              Damage.macro(target),
              s.liquid_units[Damage.macro(target)] / liquid_capacity(s)
            ) ->
          {nil, s}

        true ->
          # 宏格身份使用格原点，施法另需保留实际进入的微格以求命中面。
          if tool["action"] == "magic",
            do: {Map.put(target, :hit_micro, micro), s},
            else: {target, s}
      end
    end

    # 首次进入片外微格即终止，不能先读片外数据，也不能因远端越界而丢弃近处首面。
    at =
      case {tool["action"], Map.get(state, :shard_bounds)} do
        {"magic", %VoxelRegion.ShardBounds{} = bounds} ->
          fn micro, s ->
            if VoxelRegion.ShardBounds.owns_cell?(bounds, Damage.macro(%{micro: micro})),
              do: at.(micro, s),
              else: {:outside_shard, s}
          end

        _ ->
          at
      end

    case Damage.raycast(actor.eye, r.direction, tool["range_macro"], state, at) do
      {:ok, :outside_shard, next} -> {:error, :outside_shard, next}
      result -> result
    end
  end

  @doc """
  按服务端权威眼点序列解析目标：首射使用 `actor.eye`，若未命中满足 `match_fn` 的预期目标且 `actor` 携带
  `SceneServer.Movement.Player` 经权威碰撞步进生成的额外 `aim_eyes`（消除客户端 `lead_ticks` 预测超前导致的移动平行射线偏移），
  依次沿同一 `request.direction` 复验；全部不匹配时返回首射原始结果（不改变静止态与反例行为）。
  """
  def resolve_tool_target(state, actor, request, tool, match_fn) when is_function(match_fn, 1) do
    first = tool_target(state, actor, request, tool)

    case first do
      {:ok, target, next_state} ->
        if match_fn.(target) do
          {:ok, target, actor.eye, next_state}
        else
          retry_aim_eyes(next_state, actor, request, tool, match_fn, first)
        end

      {:error, _reason, next_state} ->
        retry_aim_eyes(next_state, actor, request, tool, match_fn, first)
    end
  end

  defp retry_aim_eyes(state, actor, request, tool, match_fn, fallback) do
    extras =
      actor
      |> Map.get(:aim_eyes, [])
      |> Enum.reject(&(&1 == actor.eye))

    Enum.reduce_while(extras, {:miss, state}, fn eye, {:miss, current} ->
      case tool_target(current, %{actor | eye: eye}, request, tool) do
        {:ok, target, next_state} ->
          if match_fn.(target),
            do: {:halt, {:ok, target, eye, next_state}},
            else: {:cont, {:miss, next_state}}

        {:error, _reason, next_state} ->
          {:cont, {:miss, next_state}}
      end
    end)
    |> case do
      {:ok, target, eye, next_state} -> {:ok, target, eye, next_state}
      {:miss, _} -> fallback
    end
  end

  # Real B7 thin water must not occlude the stone below, and a phase/ice aim
  # above the actual surface must not hit the collision slab's rounded top.
  def finite_phase_ray?(eye, direction, range, cell, height) do
    Enum.reduce_while(0..2, {0.0, range}, fn axis, {enter, leave} ->
      low = elem(cell, axis) * 1.0
      high = low + if(axis == 1, do: height, else: 1.0)
      origin = elem(eye, axis)
      d = elem(direction, axis)

      if d == 0 do
        if origin >= low and origin <= high, do: {:cont, {enter, leave}}, else: {:halt, false}
      else
        a = (low - origin) / d
        b = (high - origin) / d
        enter = max(enter, min(a, b))
        leave = min(leave, max(a, b))
        if enter <= leave, do: {:cont, {enter, leave}}, else: {:halt, false}
      end
    end) != false
  end

  # 附件槽改变时，同笔更新整件 HP、逐槽显热和设备剩余能源。
  def attachment_damage(before, state) do
    # 只看提交前后被删、新增或改值的槽（damage 无过期行）：逐槽行（4）的键由槽与提交前的值确定，
    # 整件行（3）的键由实例 ID 确定，其余实例的槽没变、最大 HP 不变。
    lost = changed_attachments(before, state)

    # 只有本笔丢了槽的附件可能整件消失：同一附件的槽都在锚点一宏格内，查槽所在区与相邻区即可，不扫全部槽。
    dead =
      for {slot, {id, _}} <- lost,
          Map.has_key?(state.attachment_owners, id),
          not Enum.any?(
            attachments_around_region(state, Attachments.region(slot)),
            &match?({_, {^id, _}}, &1)
          ),
          uniq: true,
          do: id

    state = %{state | attachment_owners: Map.drop(state.attachment_owners, dead)}
    ids = MapSet.new(lost ++ changed_attachments(state, before), fn {_, {id, _}} -> id end)

    keys =
      for(
        {slot, value} <- lost,
        do: Damage.key(%{Attachments.identity(slot, value) | granularity: 4})
      ) ++ for(id <- Enum.sort(ids), do: {3, id})

    keys
    |> Enum.flat_map(fn key -> for {:ok, t} <- [Map.fetch(before.damage, key)], do: {key, t} end)
    |> Enum.reduce({state, []}, fn
      {key, %{granularity: 4} = t}, {s, rows} ->
        if Map.get(s.attachments, Attachments.slot(t)) == {t.incarnation, t.material} do
          {s, rows}
        else
          energy =
            VoxelRegion.ThermalAttachments.volume(Attachments.slot(t), s.properties) *
              s.properties.materials[t.material]["heat_capacity_per_macro"] *
              (t.temperature_kelvin - ambient_at(s, Damage.macro(t)))

          thermal =
            s.thermal
            |> Map.update(:removed_j, energy, &(&1 + energy))
            |> Map.update(
              :discarded_fuel_j,
              Map.get(t, :remaining_fuel_j, 0.0),
              &(&1 + Map.get(t, :remaining_fuel_j, 0.0))
            )

          {%{s | damage: Map.delete(s.damage, key), thermal: thermal},
           [%{t | hp: 0.0, flags: 1, seq: s.seq, request_id: 0} | rows]}
        end

      {key, %{granularity: 3} = t}, {s, rows} ->
        maximum = attachment_max_hp(s, t)

        cond do
          maximum == t.max_hp ->
            {s, rows}

          maximum == 0 ->
            {%{s | damage: Map.delete(s.damage, key)},
             [%{t | hp: 0.0, flags: 1, seq: s.seq, request_id: 0} | rows]}

          true ->
            row = %{t | max_hp: maximum, hp: t.hp * maximum / t.max_hp, seq: s.seq, request_id: 0}
            {%{s | damage: Map.put(s.damage, key, row)}, [row | rows]}
        end

      _, acc ->
        acc
    end)
  end

  # 权威射线决定实际微格和材料；g=1 局部格须精确命中同一微格，g=2 整件按实例归属与代次校验。
  def same_tool_target?(%{granularity: 1} = hit, %{granularity: 1} = request),
    do:
      hit.micro == request.micro and hit.owner == request.owner and
        hit.incarnation == request.incarnation

  def same_tool_target?(%{granularity: 2} = hit, %{granularity: 2} = request),
    do: hit.owner == request.owner and hit.incarnation == request.incarnation

  def same_tool_target?(hit, request), do: same_target?(hit, request)

  def attack_target(before, state, actor, request, target, tool) do
    case admit_tool(state, actor, request, tool) do
      {:ok, state} -> apply_attack(before, state, actor, request, target, tool)
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  @doc "接纳一次工具段并更新该工具的频率；范围内多个对象共用这次授权。"
  def admit_tool(state, actor, request, tool),
    do: with_tool_session(state, actor, request, tool, fn -> {:ok, state} end)

  @doc "作业只在提交成功后保留工具冷却与监视，缺页重放或拒单不会消耗额度。"
  def with_tool_session(state, actor, request, tool, commit) do
    # 同一会话只比较 Gate 入口时钟；World/Player 的处理抖动不改变输入相位。
    now = actor.received_us
    id = tool["tool_id"]
    previous = tool_session(state, actor.player, id)
    interval = ceil(tool["interval_seconds"] * 1_000_000)

    case Damage.admit_attack(
           previous,
           request.client_intent_seq,
           now,
           interval,
           actor.tick_us,
           actor.identity
         ) do
      {:error, reason} ->
        Logger.info(
          "voxel_tool_rate request_id=#{request.request_id} client_seq=#{request.client_intent_seq} result=#{reason} clock_node=#{Map.get(actor, :clock_node)} received_us=#{now} tat_us=#{previous.next_us} tick_us=#{actor.tick_us}"
        )

        {:error, reason}

      {:ok, session} ->
        Logger.info(
          "voxel_tool_rate request_id=#{request.request_id} client_seq=#{request.client_intent_seq} result=admitted clock_node=#{Map.get(actor, :clock_node)} received_us=#{now} next_us=#{session.next_us} borrowed_us=#{max(0, session.next_us - interval - now)} tick_us=#{actor.tick_us}"
        )

        with {:ok, next} <- commit.() do
          unless Map.has_key?(state.tool_sessions, actor.player),
            do: Process.monitor(actor.player)

          {:ok, put_tool_session(next, actor.player, id, session)}
        end
    end
  end

  @doc """
  工具频率按“角色 × 工具”各一份 GCRA（设计 §6.2：技能各自冷却，无公共冷却）；同一工具打人／挖地仍共用一份。
  外层按角色进程分组：角色首次登记时监视一次，DOWN 时整组删除。
  """
  def tool_session(state, player, tool_id), do: state.tool_sessions[player][tool_id]

  def put_tool_session(state, player, tool_id, session),
    do: %{
      state
      | tool_sessions:
          Map.update(
            state.tool_sessions,
            player,
            %{tool_id => session},
            &Map.put(&1, tool_id, session)
          )
    }

  @doc """
  战斗重构 Phase 2：野怪或野外重型冲击对单个宏格的统一完整度响应入口。
  与玩家工具共享 `VoxelRegion.Damage.amount/3` 与 `VoxelRegion.Access` 保护校验，
  区别仅在于主体为 `{:mob, mob_id}`（只允许无主野外格）且归零破坏不发放任何采掘掉落。
  """
  def apply_wild_impact(state, mob_id, {mx, my, mz} = macro_cell, impact_spec) do
    principal = {:mob, mob_id}

    with :ok <-
           VoxelRegion.Access.authorize_cells(
             principal,
             state.protection,
             [macro_cell],
             :wild_impact
           ),
         :ok <- Edits.guard_damage(state, macro_cell, principal) do
      micro = {mx * @micro, my * @micro, mz * @micro}

      case fetch_target_at(micro, state) do
        {:ok, nil, next_state} ->
          {:reply, {:error, :empty_cell}, next_state}

        {:error, reason, next_state} ->
          {:reply, {:error, reason}, next_state}

        {:ok, %{granularity: 0} = hit, state} ->
          before = state
          target = property_state(state, hit)
          material = Map.fetch!(state.properties.materials, target.material)

          tool_like = %{
            "action" => Map.get(impact_spec, :action, "damage"),
            "power" => Map.fetch!(impact_spec, :power) * 1.0
          }

          amount = Damage.amount(material, tool_like, 0)

          if amount <= 0.0 do
            {:reply, {:ok, :resisted}, state}
          else
            updated = %{target | hp: max(0.0, target.hp - amount), seq: state.seq + 1}

            if updated.hp == 0.0 do
              case destroy_target(
                     before,
                     %{state | damage: Map.put(state.damage, Damage.key(updated), updated)},
                     principal,
                     updated,
                     %{}
                   ) do
                {:reply, {:ok, seq}, next} ->
                  {:reply, {:ok, %{seq: seq, destroyed: true, hp: 0.0}}, next}

                {:reply, {:error, reason}, next} ->
                  {:reply, {:error, reason}, next}
              end
            else
              next = %{
                state
                | seq: state.seq + 1,
                  damage: Map.put(state.damage, Damage.key(updated), updated)
              }

              txn = %{
                seq: next.seq,
                entries: [],
                coarse: [],
                property_states: [updated],
                epochs: %{}
              }

              case Log.append_log(before, next, txn, principal) do
                :ok ->
                  next = Log.remember_entry(next, txn)
                  Observation.fanout(next, txn)
                  next = Observation.fanout_canonical(next, txn, [], [], before)
                  {:reply, {:ok, %{seq: next.seq, destroyed: false, hp: updated.hp}}, next}

                {:error, reason} ->
                  {:reply, {:error, reason}, before}
              end
            end
          end

        {:ok, _non_macro, next_state} ->
          {:reply, {:error, :unsupported_granularity}, next_state}
      end
    else
      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  # 同一范围段只在上层接纳一次；此处复用原材料作用与事务语义，不再按对象扣频率。
  @doc "对一个已授权语义对象应用既有工具效果与事务，不重复接纳频率。"
  def apply_attack(before, state, actor, request, target, tool) do
    tool =
      if tool["action"] == "damage.impact.pick" do
        power = VoxelRegion.World.Items.best_mining_power(state, actor.cid)
        if is_number(power), do: Map.put(tool, "power", power), else: tool
      else
        tool
      end

    cond do
      tool["action"] == "protection.claim" ->
        Claims.claim_region(before, state, actor, request, target, tool)

      tool["action"] == "circuit.toggle" ->
        if VoxelRegion.World.ProfileGate.module_disabled?(state, :circuit),
          do: {:reply, {:error, :module_disabled}, before},
          else: toggle_switch(before, state, actor, request, target)

      tool["action"] == "beacon.use" ->
        VoxelRegion.World.Beacons.use_tool(before, state, actor, request, target, tool)

      # R8-04 增量 3：电源安装、补能与加热器投料退役（目录 retired_tools）。迁移前的旧目录仍可加载，其工具只被拒绝。
      tool["action"] in ["circuit.install", "circuit.feed", "heat"] ->
        {:reply, {:error, :retired_tool}, state}

      # 徒手分选 ore.sort 走背包生产通道，不是对准世界格的 tool_intent；显式拒绝，禁止落入损伤分支。
      tool["action"] == "ore.sort" ->
        {:reply, {:error, :invalid_tool}, before}

      String.starts_with?(tool["action"], "combustion.") ->
        operate_combustion(before, state, actor, request, target, tool)

      tool["action"] in ["phase.cool", "phase.heat"] ->
        Phases.operate_phase(before, state, actor, request, target, tool)

      phase_target?(state, target) and not Phase.liquid?(target.material) ->
        Phases.damage_phase_solid(before, state, actor, request, target, tool)

      target.granularity == 1 and request.action == 1 ->
        apply_local_micro_attack(before, state, actor, request, target, tool)

      true ->
        material = Map.fetch!(state.properties.materials, target.material)

        amount =
          if target.granularity == 3,
            do:
              Damage.amount(material, tool, 0) * target.max_hp /
                material["max_hp_per_macro"],
            else: Damage.amount(material, tool, target.granularity)

        target = %{target | hp: max(0.0, target.hp - amount), seq: state.seq + 1}

        cond do
          target.granularity == 2 and not leaf_component?(state, target.owner) ->
            {:reply, {:error, :not_a_leaf_component}, before}

          amount == 0.0 ->
            {:reply, {:error, :ineffective_tool}, state}

          target.granularity == 3 and (request.action == 2 or target.hp == 0.0) ->
            AttachmentOps.destroy_attachment(before, state, actor, request, target)

          request.action == 2 ->
            dismantle_target(before, state, actor, request, target)

          target.hp == 0.0 and target.granularity == 2 ->
            dismantle_target(before, state, actor, request, target)

          target.hp == 0.0 ->
            {state, settlement} =
              if not VoxelRegion.World.ProfileGate.creative_supply?(state) and
                   target.material in state.production_materials and
                   Production.drop_table(state, target.material) == nil do
                Production.settle_material(
                  state,
                  actor.cid,
                  target.material,
                  recover_units(
                    state,
                    target,
                    @micro * @micro * @micro * state.material_units_per_micro
                  )
                )
              else
                {state, %{}}
              end

            destroy_target(
              before,
              %{state | damage: Map.put(state.damage, Damage.key(target), target)},
              VoxelRegion.Access.character_principal(actor),
              target,
              settlement
              |> Map.put(:recovery_cid, actor.cid)
              |> Map.merge(Observation.operation_metadata(before, actor, request, 1, target))
            )

          true ->
            state = %{
              state
              | seq: state.seq + 1,
                damage: Map.put(state.damage, Damage.key(target), target)
            }

            txn =
              %{
                seq: state.seq,
                entries: [],
                coarse: [],
                property_states: [target],
                epochs: %{}
              }
              |> Map.merge(Observation.operation_metadata(before, actor, request, 0, target))
              |> VoxelRegion.World.Interactions.settle(state)

            principal = VoxelRegion.Access.character_principal(actor)

            result =
              with :ok <- Edits.guard_damage(state, Damage.macro(target), principal),
                   do: Log.append_log(before, state, txn, principal)

            case result do
              :ok ->
                state = Log.remember_entry(state, txn)
                Observation.fanout(state, txn)
                state = Observation.fanout_canonical(state, txn, [], [], state)

                Logger.info(
                  "voxel_damage seq=#{state.seq} target=#{inspect(target.micro)} material=#{target.material} hp=#{target.hp} max_hp=#{target.max_hp} geometry=false"
                )

                {:reply, {:ok, state.seq}, state}

              {:error, reason} ->
                {:reply, {:error, reason}, before}
            end
        end
    end
  end

  # 全局系统功能（R8-04 增量 2）：开关是材料（目录 circuit_switch），不是设备。G 翻转命中格（微格按 granularity 1
  # 热身份）或附件整件属性行上的 closed，缺省断开；与其他属性一样随日志持久化并复制，电路在下一次求解时读取。
  def toggle_switch(before, state, actor, request, target) do
    if request.action == 1 and
         Map.get(state.properties.materials[target.material], "circuit_switch", false) do
      identity = Map.take(target, [:micro, :granularity, :incarnation, :owner, :material])
      identity = if identity.granularity == 2, do: %{identity | granularity: 1}, else: identity
      row = property_state(state, identity)

      # 复制记录不带请求号（属性批次要求 0，客户端据此拒收整帧；switch-02 实跑）。
      row =
        Map.merge(row, %{
          closed: not Map.get(row, :closed, false),
          seq: state.seq + 1,
          request_id: 0
        })

      next = %{state | seq: state.seq + 1, damage: Map.put(state.damage, Damage.key(row), row)}
      txn = %{seq: next.seq, entries: [], coarse: [], property_states: [row], epochs: %{}}

      case Log.append_log(before, next, txn, VoxelRegion.Access.character_principal(actor)) do
        :ok ->
          next = Log.remember_entry(next, txn)
          Observation.fanout(next, txn)
          next = Observation.fanout_canonical(next, txn, [], [], before)

          Logger.info(
            "voxel_switch seq=#{next.seq} cid=#{actor.cid} granularity=#{row.granularity} micro=#{inspect(row.micro)} incarnation=#{row.incarnation} closed=#{row.closed}"
          )

          {:reply, {:ok, next.seq}, next}

        {:error, reason} ->
          {:reply, {:error, reason}, before}
      end
    else
      {:reply, {:error, :not_a_switch}, state}
    end
  end

  # Global system: a tool operates on the exact hit thermal node; HP continues
  # to belong to the existing macro / leaf / attachment damage authority.
  def operate_combustion(before, state, actor, request, target, tool) do
    material = Map.fetch!(state.properties.materials, target.material)

    cond do
      request.action != 1 or state.thermal == nil ->
        {:reply, {:error, :thermal_unavailable}, before}

      not Combustion.combustible?(material) or not is_number(material["heat_capacity_per_macro"]) ->
        {:reply, {:error, :not_combustible}, before}

      true ->
        granularity =
          case target.granularity do
            2 -> 1
            3 -> 4
            other -> other
          end

        row =
          property_state(
            state,
            %{target | granularity: granularity}
            |> Map.take([
              :micro,
              :granularity,
              :incarnation,
              :owner,
              :material,
              :fine_brick,
              :mass_fraction
            ])
          )

        row = Map.put(row, :request_id, request.request_id)
        combustion_operation(before, state, actor, row, tool, material)
    end
  end

  def combustion_operation(before, state, actor, target, tool, material) do
    volume = combustion_volume(state, target)
    capacity = material["heat_capacity_per_macro"] * volume
    ambient = ambient_at(state, Damage.macro(target))
    temperature = Map.get(target, :temperature_kelvin, ambient)
    units = ceil(tool["fuel_units"] * state.material_units_per_micro * volume)
    action = tool["action"]

    cond do
      action == "combustion.ignite" and Map.get(target, :burning, false) ->
        {:reply, {:error, :already_burning}, before}

      action == "combustion.ignite" and Map.get(target, :remaining_fuel_j, 1.0) <= 0 ->
        {:reply, {:error, :fuel_exhausted}, before}

      action == "combustion.extinguish" and not Map.get(target, :burning, false) ->
        {:reply, {:error, :not_burning}, before}

      not VoxelRegion.World.ProfileGate.creative_supply?(state) and
          Map.get(state.material_balances, {actor.cid, tool["fuel_material_id"]}, 0) < units ->
        {:reply, {:error, :insufficient_material}, before}

      true ->
        {state, settlement} =
          if VoxelRegion.World.ProfileGate.creative_supply?(state) do
            {state, %{material_balances: %{}}}
          else
            Production.settle_material(state, actor.cid, tool["fuel_material_id"], -units)
          end

        {row, thermal} =
          if action == "combustion.ignite" do
            energy = tool["heat_energy_j"] * volume
            row = Map.put(target, :temperature_kelvin, temperature + energy / capacity)

            row =
              if row.temperature_kelvin >= material["ignition_kelvin"],
                do: Combustion.ignite(row, material, volume),
                else: row

            thermal =
              state.thermal
              |> Map.update!(:supplied_j, &(&1 + energy))
              |> Map.update(:ignition_j, energy, &(&1 + energy))

            {row, thermal}
          else
            removed =
              min(max(0.0, capacity * (temperature - ambient)), tool["cooling_energy_j"] * volume)

            row =
              target
              |> Combustion.extinguish()
              |> Map.put(:temperature_kelvin, temperature - removed / capacity)

            thermal =
              state.thermal
              |> Map.update(:removed_j, removed, &(&1 + removed))
              |> Map.update(:combustion_removed_j, removed, &(&1 + removed))

            {row, thermal}
          end

        commit_combustion(
          before,
          %{state | thermal: thermal},
          VoxelRegion.Access.character_principal(actor),
          row,
          settlement
        )
    end
  end

  def commit_combustion(before, state, principal, row, settlement) do
    row = %{row | seq: state.seq + 1, request_id: 0}
    thermal = %{state.thermal | active: true}

    next =
      %{
        state
        | seq: state.seq + 1,
          damage: Map.put(state.damage, Damage.key(row), row),
          thermal: thermal
      }
      |> Thermal.rebuild_work()

    initialized =
      if Map.has_key?(row, :remaining_fuel_j) and
           not Map.has_key?(Map.get(before.damage, Damage.key(row), %{}), :remaining_fuel_j),
         do: row.remaining_fuel_j,
         else: 0.0

    next = %{
      next
      | thermal: Map.update(next.thermal, :fuel_initialized_j, initialized, &(&1 + initialized))
    }

    txn =
      Map.merge(
        %{seq: next.seq, entries: [], coarse: [], property_states: [row], thermal: next.thermal},
        settlement
      )

    case Log.append_log(before, next, txn, principal) do
      :ok ->
        next = Log.remember_entry(next, txn)
        Observation.fanout(next, txn)
        next = Observation.fanout_canonical(next, txn, [], [], before)

        Logger.info(
          "voxel_combustion_input seq=#{next.seq} target=#{inspect(row.micro)} granularity=#{row.granularity} burning=#{Map.get(row, :burning, false)} remaining_fuel_j=#{Map.get(row, :remaining_fuel_j, 0.0)} power_w=#{Map.get(row, :power_w, 0.0)}"
        )

        {:reply, {:ok, next.seq}, next}

      {:error, reason} ->
        {:reply, {:error, reason}, before}
    end
  end

  def leaf_component?(state, owner),
    do: not Enum.any?(state.instances, fn {_, i} -> Map.get(i, :parent_id, {0, 0}) == owner end)

  def dismantle_target(before, _state, _actor, _request, %{granularity: 0, owner: {0, 0}}) do
    {:reply, {:error, :not_a_component}, before}
  end

  def dismantle_target(before, state, actor, request, %{granularity: 0} = target) do
    {state, settlement} =
      if VoxelRegion.World.ProfileGate.creative_supply?(state) do
        {state, %{}}
      else
        units =
          recover_units(state, target, @micro * @micro * @micro * state.material_units_per_micro)

        Production.settle_material(state, actor.cid, target.material, units)
      end

    destroy_target(
      before,
      state,
      VoxelRegion.Access.character_principal(actor),
      target,
      settlement
      |> Map.put(:recovery_cid, actor.cid)
      |> Map.merge(Observation.operation_metadata(before, actor, request, 1, target))
    )
  end

  def dismantle_target(before, state, actor, request, target) do
    case Map.get(state.instances, target.owner) do
      %{fine: _} = fine_row ->
        VoxelRegion.World.Fine.remove(
          state,
          target.owner,
          fine_row,
          actor |> Map.put(:operation_kind, 1) |> Map.put(:operation_request, request)
        )

      _inst ->
        # 拆卸只认权威射线命中的叶子 occurrence，不采用客户端选中的父级。
        if not leaf_component?(state, target.owner) do
          {:reply, {:error, :not_a_leaf_component}, before}
        else
          ids = MapSet.new([target.owner])
          cells = micro_owner_cells(state, ids)

          # 免费作者结构件（local_damage == true 且 placed_by == nil）拆收一律 0 返料
          free_author_local? =
            local_damage_owner?(state, target.owner) and
              Map.get(Map.get(state.instances, target.owner, %{}), :placed_by) == nil

          amounts =
            if free_author_local? do
              %{}
            else
              for cell <- cells,
                  {slot, {material, owner}} <- Map.fetch!(state.refined, cell),
                  owner == target.owner and material in state.production_materials,
                  reduce: %{} do
                counts ->
                  row = %{
                    micro: Prefab.micro_coord(cell, slot),
                    granularity: 1,
                    incarnation: elem(owner, 0),
                    owner: owner,
                    material: material
                  }

                  units = recover_units(state, row, state.material_units_per_micro)
                  Map.update(counts, material, units, &(&1 + units))
              end
            end

          {state, balances} =
            if VoxelRegion.World.ProfileGate.creative_supply?(state) do
              {state, %{}}
            else
              Enum.reduce(amounts, {state, %{}}, fn {material, units}, {s, balances} ->
                {s, settlement} = Production.settle_material(s, actor.cid, material, units)
                {s, Map.merge(balances, settlement.material_balances)}
              end)
            end

          settlement =
            if(map_size(balances) == 0, do: %{}, else: %{material_balances: balances})
            |> Map.put(:recovery_cid, actor.cid)
            |> Map.merge(Observation.operation_metadata(before, actor, request, 1, target))

          # Include a tombstone even when a small leaf dies on its first hit.
          damaged = %{before | damage: Map.put(before.damage, Damage.key(target), target)}

          case Prefabs.prefab_reply(
                 damaged,
                 Prefabs.clear_subtree(state, ids, cells),
                 VoxelRegion.Access.character_principal(actor),
                 cells,
                 settlement
               ) do
            {:reply, {:error, reason}, _} -> {:reply, {:error, reason}, before}
            result -> result
          end
        end
    end
  end

  # Phase 3 统一局部格工具打击（granularity: 1 结构微格 + Fine64 Solid 活砖）：
  # 无量纲 f_left 分配 -> 归零时有界微渣清理（K_max=16） -> 逐来源整数材料与燃料守恒结算 -> 单笔原子提交。
  defp apply_local_micro_attack(before, state, actor, request, target, tool) do
    principal = VoxelRegion.Access.character_principal(actor)

    case VoxelRegion.World.DamageDistribution.tool_sphere_damage(state, principal, target, tool) do
      {:error, reason} ->
        {:reply, {:error, reason}, state}

      {:ok, %{rows: rows, dead_micros: [], dead_fine_bricks: []}} ->
        next_damage =
          Enum.reduce(rows, state.damage, fn r, acc -> Map.put(acc, Damage.key(r), r) end)

        next = %{state | seq: state.seq + 1, damage: next_damage}

        txn =
          %{
            seq: next.seq,
            entries: [],
            coarse: [],
            property_states: rows,
            epochs: %{}
          }
          |> Map.merge(Observation.operation_metadata(before, actor, request, 0, target))
          |> VoxelRegion.World.Interactions.settle(next)

        case Log.append_log(before, next, txn, principal) do
          :ok ->
            next = Log.remember_entry(next, txn)
            Observation.fanout(next, txn)
            next = Observation.fanout_canonical(next, txn, [], [], next)
            {:reply, {:ok, next.seq}, next}

          {:error, reason} ->
            {:reply, {:error, reason}, before}
        end

      {:ok, %{rows: rows, dead_micros: dead_micros, dead_fine_bricks: dead_fine_bricks}} ->
        # 构造主破坏后的候选状态，运行有界微渣清理（K_max=16，四柱吊脚楼/桥梁/浮空岛早停保护）
        {pruned_micros, pruned_fine} =
          VoxelRegion.World.DebrisPruner.prune_after_removals(
            state,
            principal,
            dead_micros,
            dead_fine_bricks
          )

        all_micros = dead_micros ++ pruned_micros
        all_fine = dead_fine_bricks ++ pruned_fine

        # 逐格按付费来源（免费作者件 0 返料）与剩余燃料精确结算回收材料
        {state, balances} = settle_local_removals(state, actor.cid, all_micros, all_fine)

        next_damage =
          Enum.reduce(rows, state.damage, fn r, acc -> Map.put(acc, Damage.key(r), r) end)

        settlement =
          if(map_size(balances) == 0, do: %{}, else: %{material_balances: balances})
          |> Map.put(:recovery_cid, actor.cid)
          |> Map.put(:property_states, rows)
          |> then(fn s ->
            if(all_micros != [],
              do: Map.put(s, :removed_micros, Enum.map(all_micros, & &1.micro)),
              else: s
            )
          end)
          |> then(fn s ->
            if(all_fine != [], do: Map.put(s, :fine_removed_bricks, all_fine), else: s)
          end)
          |> Map.merge(Observation.operation_metadata(before, actor, request, 1, target))

        case Edits.apply_batch(%{state | damage: next_damage}, principal, [], false, settlement) do
          {:ok, next} -> {:reply, {:ok, next.seq}, next}
          {:error, reason} -> {:reply, {:error, reason}, before}
        end
    end
  end

  defp settle_local_removals(state, cid, micros, fine_bricks) do
    if VoxelRegion.World.ProfileGate.creative_supply?(state) do
      {state, %{}}
    else
      do_settle_local_removals(state, cid, micros, fine_bricks)
    end
  end

  defp do_settle_local_removals(state, cid, micros, fine_bricks) do
    micro_amounts =
      Enum.reduce(micros, %{}, fn %{micro: micro, owner: owner, material: mat}, acc ->
        free_author_local? =
          local_damage_owner?(state, owner) and
            Map.get(Map.get(state.instances, owner, %{}), :placed_by) == nil

        if mat in state.production_materials and not free_author_local? do
          row = %{
            micro: micro,
            granularity: 1,
            incarnation: elem(owner, 0),
            owner: owner,
            material: mat
          }

          units = recover_units(state, row, state.material_units_per_micro)
          if units > 0, do: Map.update(acc, mat, units, &(&1 + units)), else: acc
        else
          acc
        end
      end)

    all_amounts =
      Enum.reduce(fine_bricks, micro_amounts, fn %{
                                                   micro: micro,
                                                   owner: owner,
                                                   fine_brick: bit_idx
                                                 },
                                                 acc ->
        case Map.get(state.instances, owner) do
          %{fine: _, placed_by: paid_cid} = row when paid_cid != nil ->
            case VoxelRegion.World.Fine.brick_units(state, row, owner, micro, bit_idx) do
              {:ok, map} ->
                Enum.reduce(map, acc, fn {m, u}, inner ->
                  if u > 0 and m in state.production_materials,
                    do: Map.update(inner, m, u, &(&1 + u)),
                    else: inner
                end)

              _ ->
                acc
            end

          _ ->
            acc
        end
      end)

    Enum.reduce(all_amounts, {state, %{}}, fn {mat, units}, {s, balances} ->
      {s, settled} = Production.settle_material(s, cid, mat, units)
      {s, Map.merge(balances, settled.material_balances)}
    end)
  end

  # 只读取实际剩余燃料；回收比例和取整规则由燃烧模块统一定义。
  def recover_units(state, target, units) do
    row = Map.get(state.damage, Damage.key(target), target)
    volume = if Map.has_key?(row, :remaining_fuel_j), do: combustion_volume(state, target)
    Combustion.recover_units(row, state.properties.materials[target.material], volume, units)
  end

  def attachment_recovery(state, slots) do
    Enum.reduce(slots, 0, fn slot, total ->
      row =
        Attachments.identity(slot, Map.fetch!(state.attachments, slot))
        |> Map.put(:granularity, 4)

      total + recover_units(state, row, Attachments.units([slot], state.properties))
    end)
  end

  def destroy_target(before, state, principal, %{granularity: 0} = target, settlement) do
    case Edits.apply_batch(state, principal, [{Damage.macro(target), 0}], false, settlement) do
      {:ok, next} -> {:reply, {:ok, next.seq}, next}
      {:error, reason} -> {:reply, {:error, reason}, before}
    end
  end

  # Macro epochs track replacement even back to the same material. Refined identity
  # is its exact micro + occurrence birth; neighbouring damage survives local edits.
  def damage_geometry(before, state, cells, macro_cells, preserved_phase) do
    cells = MapSet.new(cells)
    epochs = Map.new(macro_cells, &{&1, state.seq})
    updated_epochs = VoxelRegion.EpochChunk.merge(state.epochs, epochs)

    # 只取提交前这些格上目标的行（damage 无过期行，Canonical.damage_rows_in/3），不扫全部 damage。
    removed =
      before
      |> damage_rows_in(state, cells)
      |> Enum.filter(fn t ->
        if t.granularity not in [3, 4] and MapSet.member?(cells, Damage.macro(t)) do
          {current, _} = target_at(t.micro, %{state | epochs: updated_epochs})

          current == nil or
            if t.granularity == 1,
              do: not same_target?(current, t),
              else: Damage.key(current) != Damage.key(t)
        else
          false
        end
      end)

    damage = Map.drop(state.damage, Enum.map(removed, &Damage.key/1))
    states = Enum.map(removed, &%{&1 | hp: 0.0, flags: 1, seq: state.seq, request_id: 0})

    thermal =
      if state.thermal do
        sources =
          Map.reject(state.thermal.sources, fn {cell, source} ->
            if MapSet.member?(cells, cell) do
              {current, _} = target_at(source.target.micro, state)
              current == nil or not same_target?(current, source.target)
            else
              false
            end
          end)

        # 弃置账的浮点和按格键序累加（不取 map 遍历次序）。
        discarded =
          state.thermal.sources
          |> Enum.reject(fn {cell, _} -> Map.has_key?(sources, cell) end)
          |> Enum.sort()
          |> Enum.reduce(0.0, fn {_, s}, sum -> sum + s.remaining_j end)

        %{state.thermal | active: true, sources: sources}
        |> Map.update(:discarded_source_j, discarded, &(&1 + discarded))
        |> account_removal(removal_cost(before, removed, preserved_phase))
      end

    {state, attachment_states} =
      attachment_damage(before, %{state | damage: damage, thermal: thermal})

    thermal = state.thermal
    metadata = %{property_states: states ++ attachment_states, epochs: epochs}
    metadata = if thermal, do: Map.put(metadata, :thermal, thermal), else: metadata
    affected = cells |> Enum.flat_map(&[&1 | VoxelRegion.Thermal.neighbors(&1)])

    state =
      Thermal.drop_geometry(%{state | epochs: updated_epochs, thermal: thermal}, affected)

    state =
      if before.attachments == state.attachments, do: state, else: Thermal.rebuild_work(state)

    VoxelRegion.World.Structures.detach_mounts(state, cells, metadata)
  end

  def discarded_fuel(removed, preserved),
    do:
      Enum.reduce(removed, 0.0, fn t, sum ->
        if MapSet.member?(preserved, Damage.key(t)),
          do: sum,
          else: sum + Map.get(t, :remaining_fuel_j, 0.0)
      end)

  def current_actor(actor) do
    try do
      with {:ok, current} <- actor.refresh.(actor.player, actor.identity) do
        {:ok,
         Map.merge(
           current,
           Map.take(actor, [
             :received_us,
             :clock_node,
             :area_targets,
             :body_capsules,
             :floating_island_foot
           ])
         )}
      end
    catch
      :exit, _ -> {:error, :invalid_session}
    end
  end

  def tool_range(state, id) do
    result =
      with %{tools: tools} <- state.properties,
           {:ok, tool} <- Map.fetch(tools, id),
           # 显像半径只供技能展示，不授予工具、放置或附件操作射程。
           true <- tool["action"] != "magic.ore_sense",
           do: tool["range_macro"]

    if is_number(result), do: result, else: {:error, :invalid_tool}
  end

  @doc """
  人物攻击遮挡（g5 人物射线与 g6 判定区共用）：眼点沿单位方向 `direction` 走 `distance` 米，途经实占宏格／微格／构件
  或越过有附件的面槽即被挡（设计 §6.4）。液体对攻击透明（同 `tool_target/4` 对非相变工具的液体规则）；线槽无厚度不挡。
  没有损伤许可的阻挡物也不当空气。返回 `{occluded?, state}`。
  """
  def body_occluded?(state, eye, direction, distance, faces \\ nil) do
    case Damage.raycast(eye, direction, distance, state, &solid_at/2) do
      {:ok, _, state} ->
        {true, state}

      {:error, :no_target, state} ->
        faces =
          faces ||
            Attachments.faces_crossed(
              eye,
              MechanismVector.add(eye, MechanismVector.scale(direction, distance))
            )

        {Enum.any?(faces, &Map.has_key?(state.attachments, &1)), state}
    end
  end

  defp solid_at(micro, state) do
    case target_at(micro, state) do
      {%{material: material}, state} = hit ->
        if Phase.liquid?(material), do: {nil, state}, else: hit

      miss ->
        miss
    end
  end

  def intent_keys(state, {:blueprint_action_intent, actor, request}) do
    case VoxelRegion.World.BlueprintActions.binding(state, actor, request) do
      {:ok, binding} -> {:ok, Edits.edit_keys(binding.cells ++ binding.triggers)}
      {:error, _} -> {:ok, []}
    end
  end

  # g=6 战斗招式只读射程内遮挡，不落体素（micro 恒为 {0,0,0}，不是编辑坐标）。
  def intent_keys(state, {:tool_intent, actor, %{granularity: 6} = request}) do
    case tool_range(state, request.tool_id) do
      range when is_number(range) -> {:ok, tool_regions(actor, range)}
      error -> error
    end
  end

  def intent_keys(state, {:tool_intent, actor, request}) do
    with range when is_number(range) <- tool_range(state, request.tool_id),
         true <- Edits.valid_edit_coord?(Damage.macro(request)) do
      {:ok,
       tool_regions(actor, range) ++
         if(request.action == 1, do: Edits.edit_keys([Damage.macro(request)]), else: [])}
    else
      false -> {:error, :invalid_coordinate}
      error -> error
    end
  end

  def intent_keys(state, {:production_intent, actor, %{action: action} = request})
      when action in [2, 3] do
    case tool_range(state, request.tool_id) do
      range when is_number(range) ->
        {:ok, Edits.edit_keys([request.coord]) ++ tool_regions(actor, range)}

      error ->
        error
    end
  end

  def intent_keys(_, {:production_intent, _, %{action: 1} = request}),
    do: {:ok, Edits.edit_keys([request.coord])}

  def intent_keys(_, {:production_intent, _, _}), do: {:ok, []}

  def tool_regions(%{eye: {x, y, z}}, range) do
    for rx <- floor((x - range) / 64)..floor((x + range) / 64),
        ry <- floor((y - range) / 64)..floor((y + range) / 64),
        rz <- floor((z - range) / 64)..floor((z + range) / 64),
        do: {0, {rx, ry, rz}}
  end

  @doc "以移除前的热环境和真实材料量计算弃置值。保留行由相态库存或在途包持有。"
  def removal_cost(before, removed, preserved_phase) do
    removed_j =
      Enum.reduce(removed, 0.0, fn t, sum ->
        if Map.has_key?(t, :temperature_kelvin) and not phase_target?(before, t) and
             not MapSet.member?(preserved_phase, Damage.key(t)),
           do:
             sum +
               before.properties.materials[t.material]["heat_capacity_per_macro"] *
                 Damage.volume(t.granularity) * finite_volume(before, t) *
                 Map.get(t, :mass_fraction, 1.0) *
                 (t.temperature_kelvin - ambient_at(before, Damage.macro(t))),
           else: sum
      end)

    stored_j =
      Enum.reduce(removed, 0.0, fn t, sum ->
        if MapSet.member?(preserved_phase, Damage.key(t)),
          do: sum,
          else: sum + Map.get(t, :stored_j, 0.0)
      end)

    %{
      removed_j: removed_j,
      circuit_removed_j: stored_j,
      discarded_fuel_j: discarded_fuel(removed, preserved_phase)
    }
  end

  @doc "仅在几何永久退出时记一次热、燃料与储能移除账。"
  def account_removal(thermal, cost),
    do: Map.merge(thermal, cost, fn _, total, value -> total + value end)
end
