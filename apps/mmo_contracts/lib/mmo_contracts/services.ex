defmodule MmoContracts.Services do
  @moduledoc """
  全局系统功能（Hello 68）：统一服务入口（物理设施与功能 NPC 双载体触发）纯契约 SSOT。

  载体（`carrier_kind`）与服务（`service_kind`）正交分离：
  - 物理设施（`physical_anchor`）与功能 NPC（`npc_entity`）共用同一份 `ServiceEndpoint` 契约；
  - 市场（`market`）、冒险者公会委托板（`adventurer_guild`）及未来功能页共用同一发现、路由与距离校验语义。
  """

  @type carrier_kind :: :physical_anchor | :npc_entity
  @type service_kind :: :market | :adventurer_guild
  @type order_action :: :register | :promote | :accept_commission | :turn_in_commission

  @default_reach_m 6.0
  @max_reach_m 32.0

  @doc "默认服务交互半径（米）。"
  @spec default_reach_m() :: float()
  def default_reach_m, do: @default_reach_m

  @doc "服务交互半径上限（米）。"
  @spec max_reach_m() :: float()
  def max_reach_m, do: @max_reach_m

  @doc "载体类型编码：`1 = physical_anchor`、`2 = npc_entity`。"
  @spec carrier_kind_code(carrier_kind()) :: 1..2
  def carrier_kind_code(:physical_anchor), do: 1
  def carrier_kind_code(:npc_entity), do: 2

  @doc "载体类型解码。"
  @spec carrier_kind_from_code(integer()) ::
          {:ok, carrier_kind()} | {:error, :invalid_carrier_kind}
  def carrier_kind_from_code(1), do: {:ok, :physical_anchor}
  def carrier_kind_from_code(2), do: {:ok, :npc_entity}
  def carrier_kind_from_code(_), do: {:error, :invalid_carrier_kind}

  @doc "服务类型编码：`1 = market`、`2 = adventurer_guild`。"
  @spec service_kind_code(service_kind()) :: 1..2
  def service_kind_code(:market), do: 1
  def service_kind_code(:adventurer_guild), do: 2

  @doc "服务类型解码。"
  @spec service_kind_from_code(integer()) ::
          {:ok, service_kind()} | {:error, :invalid_service_kind}
  def service_kind_from_code(1), do: {:ok, :market}
  def service_kind_from_code(2), do: {:ok, :adventurer_guild}
  def service_kind_from_code(_), do: {:error, :invalid_service_kind}

  @doc "从字符串或原子解析规范服务类型（供 JSON 创世包与配置校验共用）。"
  @spec parse_service_kind(term()) :: {:ok, service_kind()} | {:error, :invalid_service_kind}
  def parse_service_kind(:market), do: {:ok, :market}
  def parse_service_kind("market"), do: {:ok, :market}
  def parse_service_kind(:adventurer_guild), do: {:ok, :adventurer_guild}
  def parse_service_kind("adventurer_guild"), do: {:ok, :adventurer_guild}
  def parse_service_kind(_), do: {:error, :invalid_service_kind}

  @doc "冒险者公会委托板动作编码：`1=register`、`2=promote`、`3=accept_commission`、`4=turn_in_commission`。"
  @spec order_action_code(order_action()) :: 1..4
  def order_action_code(:register), do: 1
  def order_action_code(:promote), do: 2
  def order_action_code(:accept_commission), do: 3
  def order_action_code(:turn_in_commission), do: 4

  @doc "冒险者公会委托板动作解码。"
  @spec order_action_from_code(integer()) ::
          {:ok, order_action()} | {:error, :invalid_order_action}
  def order_action_from_code(1), do: {:ok, :register}
  def order_action_from_code(2), do: {:ok, :promote}
  def order_action_from_code(3), do: {:ok, :accept_commission}
  def order_action_from_code(4), do: {:ok, :turn_in_commission}
  def order_action_from_code(_), do: {:error, :invalid_order_action}

  @doc "校验交互半径是否位于合法有限区间 `(0, max_reach_m]`。"
  @spec valid_reach?(term()) :: boolean()
  def valid_reach?(r) when is_number(r) and r > 0 and r <= @max_reach_m, do: true
  def valid_reach?(_), do: false

  @doc "校验 Hello 68 委托板声望字段，禁止有符号 32 位编码截断。"
  @spec check_reputation(term()) :: :ok | {:error, :reputation_out_of_range}
  def check_reputation(score) when score in -2_147_483_648..2_147_483_647, do: :ok
  def check_reputation(_), do: {:error, :reputation_out_of_range}

  @doc "单场景服务入口上限。"
  def max_endpoints, do: 64
  @doc "委托板条数上限。"
  def max_commissions, do: 32

  @doc "入口字段采用 UTF-8 字节长度。"
  def valid_endpoint_text?(id, target, label),
    do: text?(id, 1..128) and text?(target, 1..64) and text?(label, 1..64)

  @doc "校验委托板头部展示字段。"
  def valid_board_text?(v),
    do:
      text?(v.order_name, 0..64) and text?(v.character_name, 0..64) and
        text?(v.political_chain, 0..128) and text?(v.enclave_name, 0..128)

  @doc "配置与解码共享的委托字段约束。"
  def valid_commission?(
        %{
          commission_key: _,
          title: _,
          region_name: _,
          issuer_name: _,
          description: _,
          objectives_text: _,
          min_rank: _,
          service_fee_bps: _,
          reputation_reward: _,
          gross_bounty: _
        } = c
      ) do
    text?(c.commission_key, 1..64) and text?(c.title, 1..64) and text?(c.region_name, 0..64) and
      text?(c.issuer_name, 0..64) and text?(c.description, 0..256) and
      text?(c.objectives_text, 0..512) and
      c.min_rank in 1..6 and c.service_fee_bps in 0..5000 and
      c.reputation_reward in 0..2_147_483_647 and
      c.gross_bounty in 0..18_446_744_073_709_551_615
  end

  def valid_commission?(_), do: false

  defp text?(value, range),
    do: is_binary(value) and byte_size(value) in range and String.valid?(value)
end
