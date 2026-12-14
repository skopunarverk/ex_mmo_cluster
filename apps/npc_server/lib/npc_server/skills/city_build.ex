defmodule NpcServer.Skills.CityBuild do
  @moduledoc """
  分类：全局系统功能（NPC 城市规划出口 B 协同施工技能，与玩家共用同一 `WorldServer.CityProject` 权威施工入口）。

  决策稿：`docs/10-active/cross-cutting/2026-12-10-city-planner-architecture-design.md` §6.3、§8 P4。

  核心边界：
  - NPC 只提交施工键 `{project_id, plan_rev, unit_id}` 给 `WorldServer.CityProject.execute_unit/4`，
    由服务端查出唯一规范操作与分期资格，并在 `VoxelRegion.World` 既有角色权限、射程与真实材料账本中结算并同笔持久化回执；
  - 当权威返回 `:out_of_reach` 且上下文带 `body` 时，与 `NpcServer.Skills.Build` 一致复用
    `NpcServer.Blueprint.stands/2` + `NpcServer.Skills.Travel.walk/2` 走到目标单元四边外站位后重试；
  - 绝不调用任何运维/作者写 API（受 `VoxelRegion.AccessTest` 源码白名单强制守护）。
  """

  @behaviour NpcServer.Skill

  alias NpcServer.{Blueprint, Skill}
  alias NpcServer.Skills.Travel
  alias SceneServer.Movement.Player
  alias VoxelRegion.{Prefab, World}
  alias WorldServer.CityProject

  @metrics %{request_count: 0, jev_request_count: 0}
  @unreachable Skill.unreachable()

  @impl true
  def definition(_profile) do
    %{
      description:
        "按服务端批准的城市建设项目施工键 (project_id, plan_rev, unit_id) 执行一个规范施工单元（块级整地/铺路或单栋已发布建筑），" <>
          "与玩家共用同一角色权限、材料扣款与持久完工回执路径。够不着时自动走到工地站位再施工。",
      en_description:
        "Execute one approved canonical city construction unit by its key (project_id, plan_rev, unit_id) through the shared character authority and durable receipt path. Walks to a stand outside the unit footprint when out of reach.",
      parameters: %{
        type: "object",
        properties: %{
          project_id: %{type: "string"},
          plan_rev: %{type: "integer", minimum: 1},
          unit_id: %{type: "string"}
        },
        required: ["project_id", "plan_rev", "unit_id"],
        additionalProperties: false
      },
      sem: %{project_id: :project, plan_rev: :revision, unit_id: :unit},
      result_schema: %{}
    }
  end

  @doc """
  直接以 NPC 角色身份执行一个规范施工单元（供行为树/确定性协作与 `run/3` 共用同一权威入口）。
  """
  @spec execute_unit(
          GenServer.server(),
          GenServer.server(),
          map(),
          {String.t(), pos_integer(), String.t()}
        ) :: {:ok, map()} | {:error, term()}
  def execute_unit(project_server \\ CityProject, world, actor, key) do
    CityProject.execute_unit(project_server, world, actor, key)
  end

  @impl true
  def run(
        context,
        %{"project_id" => project_id, "plan_rev" => plan_rev, "unit_id" => unit_id},
        _config
      )
      when is_binary(project_id) and is_integer(plan_rev) and plan_rev > 0 and is_binary(unit_id) do
    project_server = Map.get(context, :city_project_server, CityProject)
    key = {project_id, plan_rev, unit_id}
    actor = actor_from_context(context)

    case execute_unit(project_server, context.world, actor, key) do
      {:ok, receipt} ->
        {:ok, Map.put(receipt, :metrics, @metrics)}

      {:error, :out_of_reach} ->
        if Map.has_key?(context, :body) and Map.has_key?(context, :observation) do
          approach_and_execute(context, project_server, key)
        else
          {:error, :out_of_reach, @metrics}
        end

      {:error, reason} ->
        {:error, reason, @metrics}
    end
  end

  def run(_, _, _), do: {:error, :invalid_skill_arguments, @metrics}

  defp actor_from_context(%{actor: %{} = actor}), do: actor

  defp actor_from_context(%{observation: %{self: self_obs}} = context) do
    eye =
      if Map.has_key?(self_obs, :eye) do
        self_obs.eye
      else
        Player.eye_position(self_obs.position)
      end

    %{
      cid: Map.get(context, :cid, Map.get(self_obs, :cid, 0)),
      eye: eye,
      guild_id: Map.get(context, :guild_id)
    }
  end

  defp approach_and_execute(context, project_server, {project_id, _plan_rev, unit_id} = key) do
    with {:ok, project} <- CityProject.get_project(project_server, project_id),
         {:ok, unit} <- Map.fetch(project.units, unit_id),
         {:ok, footprint} <- unit_footprint(context.world, unit) do
      if map_size(footprint) == 0 do
        {:error, :out_of_reach, @metrics}
      else
        {px, _, pz} = position = context.observation.self.position

        state = %{
          body: context.body,
          call: context.call_id,
          step: 0,
          position: position,
          half_height: context.movement_profile.half_height,
          reached: false
        }

        stands = Blueprint.stands(footprint, {floor(px), 0, floor(pz)})
        visit(stands, context, project_server, key, state)
      end
    else
      :error -> {:error, :unit_not_found, @metrics}
      {:error, reason} -> {:error, reason, @metrics}
    end
  end

  defp unit_footprint(_world, %{kind: :edits, edits: edits}) do
    {:ok, Map.new(edits)}
  end

  defp unit_footprint(world, %{
         kind: :prefab,
         definition_id: id,
         anchor_micro: anchor,
         orientation: orientation
       }) do
    with {:ok, cells} <- World.prefab_cells(world, id, anchor, orientation) do
      {:ok, Map.new(cells, fn {micro, mat} -> {elem(Prefab.macro_slot(micro), 0), mat} end)}
    end
  end

  defp visit([], _context, _project_server, _key, %{reached: false}),
    do: {:error, :unreachable, @metrics}

  defp visit([], _context, _project_server, _key, _state),
    do: {:error, :out_of_reach, @metrics}

  defp visit([stand | rest], context, project_server, key, state) do
    case Travel.walk(state, stand) do
      {:ok, state} ->
        {sx, sy, sz} = state.position
        half_h = state.half_height
        moved_actor = %{actor_from_context(context) | eye: {sx, sy + half_h, sz}}

        case execute_unit(project_server, context.world, moved_actor, key) do
          {:ok, receipt} ->
            {:ok, Map.put(receipt, :metrics, @metrics)}

          {:error, :out_of_reach} ->
            visit(rest, context, project_server, key, %{state | reached: true})

          {:error, reason} ->
            {:error, reason, @metrics}
        end

      {:error, reason, state} when reason in @unreachable ->
        visit(rest, context, project_server, key, state)

      {:error, reason, _state} ->
        {:error, reason, @metrics}
    end
  end
end
