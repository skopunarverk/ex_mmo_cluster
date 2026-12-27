defmodule VoxelRegion.World.ProfileGate do
  @moduledoc """
  分类：全局系统功能（`VoxelRegion.World` 入口的 `MmoContracts.WorldProfile` 策略决策点）。

  与 `VoxelRegion.Access` 正交协作：
  - `Access` 判定“谁（主体）能发哪类消息”；
  - `ProfileGate` 判定“当前世界的 `WorldProfile` 是否开启了对应模块与规则”。

  纯函数模块，不持状态；当世界未显式配置 `world_profile`（`nil`）时一律放行，保持既有行为兼容。
  """

  alias MmoContracts.WorldProfile

  @economy_messages [
    :set_prefab_license
  ]

  @sovereignty_messages [
    :claim_guild_region,
    :claim_units,
    :release_units,
    :freeze_protection_regions,
    :unfreeze_protection_region,
    :release_frozen_region
  ]

  @magic_messages [
    :remote_surface_query,
    :spell_intent,
    :quote_cast,
    :prepare_cast,
    :volley_step,
    :volley_step_ready,
    :volley_pose_reply,
    :volley_pose_timeout,
    :volley_dead,
    :volley_disconnected,
    :volley_moved,
    :authorize_cast,
    :check_cast,
    :cancel_cast,
    :send_caster_state,
    :caster_map_entry
  ]

  @mechanism_messages [
    :mechanism_intent,
    :mechanism_supply
  ]

  @terrain_edit_messages [
    :launch_meteor,
    :attachment_intent,
    :blueprint_action_intent,
    :prefab_intent,
    :city_unit_intent,
    :place_core
  ]

  @doc "按 `WorldProfile` 裁决一条 World 入口消息是否允许进入执行管线。"
  @spec admit(WorldProfile.t() | nil, term()) ::
          :ok | {:error, :module_disabled | :terrain_edit_disabled}
  def admit(nil, _message), do: :ok

  def admit(%WorldProfile{} = profile, message) do
    inner = unwrap(message)
    tag = message_tag(inner)

    cond do
      tag in [:launch_meteor, :halo_projectile_prepare] and
          not WorldProfile.module_enabled?(profile, :thermal) ->
        {:error, :module_disabled}

      tag in @economy_messages and not WorldProfile.module_enabled?(profile, :economy) ->
        {:error, :module_disabled}

      tag in @sovereignty_messages and not WorldProfile.module_enabled?(profile, :sovereignty) ->
        {:error, :module_disabled}

      tag in @magic_messages and not WorldProfile.module_enabled?(profile, :magic) ->
        {:error, :module_disabled}

      tag in @mechanism_messages and not WorldProfile.module_enabled?(profile, :mechanisms) ->
        {:error, :module_disabled}

      profile.rules.terrain_edit == :disabled and terrain_mutating_intent?(tag, inner) ->
        {:error, :terrain_edit_disabled}

      true ->
        :ok
    end
  end

  @doc "当前 World 状态是否显式关闭了指定模块（未配置 `world_profile` 时默认为启用）。"
  @spec module_disabled?(map(), atom()) :: boolean()
  def module_disabled?(%{world_profile: %WorldProfile{} = profile}, module),
    do: not WorldProfile.module_enabled?(profile, module)

  def module_disabled?(_, _), do: false

  @doc "当前 World 状态是否开启了免扣料无限创意供料（仅隔离沙盒世界合法开启）。"
  @spec creative_supply?(map()) :: boolean()
  def creative_supply?(%{world_profile: %WorldProfile{} = profile}),
    do: WorldProfile.creative_supply?(profile)

  def creative_supply?(_), do: false

  defp unwrap({:prepare_intent, inner}), do: unwrap(inner)
  defp unwrap({:prepared_intent, _keys, inner, _decoded}), do: unwrap(inner)
  defp unwrap({:with_character_ctx, _cid, _ctx, inner}), do: unwrap(inner)
  defp unwrap(message), do: message

  defp message_tag(msg) when is_tuple(msg) and tuple_size(msg) > 0, do: elem(msg, 0)
  defp message_tag(msg) when is_atom(msg), do: msg
  defp message_tag(_), do: nil

  # `tool_intent` action 0 为只读探测；`production_intent` action 4/5 为合成/进食，不改地形。
  defp terrain_mutating_intent?(
         :halo_projectile_prepare,
         {:halo_projectile_prepare, _, _, _, %{body: body}}
       ),
       do: is_map_key(body, :meteor)

  defp terrain_mutating_intent?(:tool_intent, {:tool_intent, _actor, %{action: 0}}), do: false
  defp terrain_mutating_intent?(:tool_intent, _), do: true

  defp terrain_mutating_intent?(:production_intent, {:production_intent, _actor, %{action: a}})
       when a in [4, 5],
       do: false

  defp terrain_mutating_intent?(:production_intent, _), do: true
  defp terrain_mutating_intent?(tag, _), do: tag in @terrain_edit_messages
end
