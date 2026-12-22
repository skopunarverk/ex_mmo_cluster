defmodule WorldServer.CityPermits do
  @moduledoc """
  全局系统功能（Sov-6）：城区地块审批流（国家声望门禁 + 租金入国库 + 保护区落盘）与边境战区据点占领编排。

  架构边界（系统正交）：
  - 城区（`security_tier == :city`）禁止自由圈地（由 Sov-3 `LandPolicy` 拦截），合法落块必须经本审批入口：
    核验目标矩形完全位于同一 `:city` 分区 → 核验申请者对主权国的个人声望达到 `min_reputation` →
    经 `DataService.Economy.post/4` 幂等划转地租至 `{:org, sovereign_id}` 国库 → 调用 `VoxelRegion.World.author_regions/2` 落盘保护区；
  - 边境战区占领（`capture_warzone/1`）严格校验目标分区 `security_tier == :warzone`，调用 `WorldServer.Sovereignty.transfer_zone/5`
    切换归属国，并向参战角色幂等发放国家声望。
  """
  require Logger

  alias DataService.{Economy, Reputation}
  alias VoxelRegion.World
  alias WorldServer.Sovereignty

  @doc "执行一次城区地块政府审批：核验分区/声望门禁 → 扣租入主权国库 → 落盘受保护区域。"
  @spec approve_plot(map()) :: {:ok, map()} | {:error, term()}
  def approve_plot(spec) when is_map(spec) do
    world_id = Map.fetch!(spec, :world_id)
    world_server = Map.fetch!(spec, :world_server)
    sov_server = Map.get(spec, :sovereignty_server, Sovereignty)
    permit_key = Map.fetch!(spec, :permit_key)
    applicant_cid = Map.fetch!(spec, :applicant_cid)
    holder = Map.fetch!(spec, :holder)
    {min_xz, max_xz} = rect = Map.fetch!(spec, :rect)
    min_rep = Map.get(spec, :min_reputation, 0)
    lease_fee = Map.get(spec, :lease_fee, 0)

    zones = Sovereignty.zones_for_rect(sov_server, world_id, rect)

    with [%{security_tier: :city, sovereign_id: sov_id} = zone] when is_integer(sov_id) <-
           zones || {:error, :not_city_zone},
         current_rep = Reputation.score(applicant_cid, sov_id),
         true <- current_rep >= min_rep || {:error, :insufficient_city_reputation},
         :ok <- collect_city_lease(permit_key, holder, sov_id, lease_fee),
         {:ok, seq} <-
           World.author_regions(world_server, [%{holder: holder, min: min_xz, max: max_xz}]) do
      Logger.info(
        "city_plot_permit_approved key=#{permit_key} world_id=#{world_id} zone_id=#{zone.zone_id} sovereign_id=#{sov_id} holder=#{inspect(holder)} fee=#{lease_fee} rep=#{current_rep} seq=#{seq}"
      )

      {:ok,
       %{
         permit_key: permit_key,
         zone_id: zone.zone_id,
         sovereign_id: sov_id,
         holder: holder,
         lease_fee: lease_fee,
         reputation: current_rep,
         seq: seq
       }}
    else
      zones when is_list(zones) -> {:error, :not_city_zone}
      {:error, _} = err -> err
    end
  end

  @doc "执行一次边境战区据点占领：校验分区为 `:warzone` → 切换归属国 → 幂等发放参战角色声望。"
  @spec capture_warzone(map()) :: {:ok, map()} | {:error, term()}
  def capture_warzone(spec) when is_map(spec) do
    world_id = Map.fetch!(spec, :world_id)
    zone_id = Map.fetch!(spec, :zone_id)
    sov_server = Map.get(spec, :sovereignty_server, Sovereignty)
    winner_nation_id = Map.fetch!(spec, :winner_nation_id)
    capture_key = Map.fetch!(spec, :capture_key)
    participants = Map.get(spec, :participant_cids, [])
    rep_reward = Map.get(spec, :reputation_reward, 0)

    boxes = Sovereignty.zone_boxes(sov_server, world_id, zone_id)

    with [{min_xz, _} | _] <- boxes,
         zone = Sovereignty.inspect_zone(sov_server, world_id, min_xz),
         true <-
           (zone.zone_id == zone_id && zone.security_tier == :warzone) || {:error, :not_warzone},
         {:ok, updated_zone} <-
           Sovereignty.transfer_zone(
             sov_server,
             world_id,
             zone_id,
             winner_nation_id,
             "warzone_capture"
           ) do
      rep_results =
        if rep_reward > 0 do
          Map.new(Enum.uniq(participants), fn cid ->
            {:ok, res} =
              Reputation.adjust(
                "#{capture_key}:rep:#{cid}",
                cid,
                winner_nation_id,
                rep_reward,
                "warzone_capture",
                %{zone_id: zone_id, world_id: world_id}
              )

            {cid, res}
          end)
        else
          %{}
        end

      Logger.info(
        "warzone_captured key=#{capture_key} world_id=#{world_id} zone_id=#{zone_id} winner_nation_id=#{winner_nation_id} participants=#{inspect(participants, charlists: :as_lists)}"
      )

      {:ok, %{zone: updated_zone, reputation: rep_results}}
    else
      [] -> {:error, :zone_not_found}
      {:error, _} = err -> err
    end
  end

  defp collect_city_lease(_key, _holder, _sov_id, 0), do: :ok

  defp collect_city_lease(permit_key, holder, sov_id, fee) when is_integer(fee) and fee > 0 do
    payer =
      case holder do
        {:character, cid} -> {:character, cid}
        {:guild, gid} -> {:org, gid}
      end

    case Economy.post(
           "#{permit_key}:lease",
           "city_plot_lease",
           [{payer, -fee}, {{:org, sov_id}, fee}],
           %{permit_key: permit_key, sovereign_id: sov_id}
         ) do
      {:ok, _tx} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end
end
