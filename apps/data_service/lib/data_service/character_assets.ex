defmodule DataService.CharacterAssets do
  @moduledoc """
  全局系统功能（水平扩展决策稿 D1）：场景无关角色资产的 PostgreSQL 单库 ACID 唯一真值。

  统一承载玩家与 NPC 共用的角色资产（按 `cid` 归属，与所在 `Scene`/`WorldShard` 无关）：
  - `character_materials`（材料余额 + 可选相态焓与浮点完整度）；
  - `character_items` 与 `character_loadouts`（物品堆叠与装备槽，转出归零同事务自动吊销）；
  - `character_caster_state`（整数 mJ 施法能量账）；
  - `character_beacon_attunements`（个人信标调谐）；
  - `character_food_receipts`（待 `SceneServer.Body` 吸收的食物回执）；
  - `prefab_licenses` / `prefab_license_holders`（蓝图商业授权）；
  - `character_asset_receipts`（全资产操作幂等与地形预扣退款凭证）。

  固定全局锁序防死锁：
  `character_asset_receipts` -> `character_materials (cid, material ASC)` ->
  `character_items (cid, item_id, slots_key ASC)` -> `character_loadouts (cid, slot ASC)` ->
  `character_caster_state (cid ASC)` -> `prefab_licenses (definition_id ASC)` ->
  `economy_accounts (id ASC)`（复用 `DataService.Economy.post_in_tx/4`）。
  """
  use MmoContracts.StateClassed, class: :durable_authoritative

  require Logger
  alias DataService.{Economy, Repo}
  alias Ecto.Adapters.SQL
  alias MmoContracts.Economy, as: Contract

  @valid_license_modes ~w(private public_free licensed_royalty)

  # ---- 只读查询 ----

  @doc "查询角色全部正余额材料列表（按 material 升序）。"
  @spec material_balances(pos_integer()) :: [
          %{material: pos_integer(), balance: non_neg_integer()}
        ]
  def material_balances(cid) when is_integer(cid) and cid > 0 do
    SQL.query!(
      Repo,
      "SELECT material, balance FROM character_materials WHERE cid = $1 AND balance > 0 ORDER BY material ASC",
      [cid]
    ).rows
    |> Enum.map(fn [mat, bal] -> %{material: mat, balance: bal} end)
  end

  @doc "查询角色单一材料余额（未开户返回 0）。"
  @spec material_balance(pos_integer(), pos_integer()) :: non_neg_integer()
  def material_balance(cid, material)
      when is_integer(cid) and cid > 0 and is_integer(material) and material > 0 do
    case SQL.query!(
           Repo,
           "SELECT balance FROM character_materials WHERE cid = $1 AND material = $2",
           [cid, material]
         ).rows do
      [[bal]] -> bal
      [] -> 0
    end
  end

  @doc "查询角色单一材料余额及相态库存 `{balance, phase_energy, phase_units}`。"
  @spec material_phase(pos_integer(), pos_integer()) ::
          {non_neg_integer(), float(), float()}
  def material_phase(cid, material)
      when is_integer(cid) and cid > 0 and is_integer(material) and material > 0 do
    case SQL.query!(
           Repo,
           "SELECT balance, phase_energy, phase_units FROM character_materials WHERE cid = $1 AND material = $2",
           [cid, material]
         ).rows do
      [[bal, pe, pu]] -> {bal, pe, pu}
      [] -> {0, 0.0, 0.0}
    end
  end

  @doc "查询角色全部正数量物品堆叠。"
  @spec item_balances(pos_integer()) :: [map()]
  def item_balances(cid) when is_integer(cid) and cid > 0 do
    SQL.query!(
      Repo,
      "SELECT item_id, slots, count FROM character_items WHERE cid = $1 AND count > 0 ORDER BY item_id ASC, slots_key ASC",
      [cid]
    ).rows
    |> Enum.map(fn [item_id, slots_map, count] ->
      %{item_id: item_id, slots: decode_slots(slots_map), count: count}
    end)
  end

  @doc "查询角色指定物品堆叠数量。"
  @spec item_count(pos_integer(), pos_integer(), list()) :: non_neg_integer()
  def item_count(cid, item_id, slots)
      when is_integer(cid) and cid > 0 and is_integer(item_id) and item_id > 0 and is_list(slots) do
    {key, _norm} = slots_key(slots)

    case SQL.query!(
           Repo,
           "SELECT count FROM character_items WHERE cid = $1 AND item_id = $2 AND slots_key = $3",
           [cid, item_id, key]
         ).rows do
      [[count]] -> count
      [] -> 0
    end
  end

  @doc "查询全服当前在持有的去重 `{item_id, slots}` 组合，供属性目录升级兼容性检查。"
  @spec distinct_held_item_stacks() :: [{pos_integer(), list()}]
  def distinct_held_item_stacks do
    SQL.query!(
      Repo,
      "SELECT DISTINCT item_id, slots FROM character_items WHERE count > 0",
      []
    ).rows
    |> Enum.map(fn [item_id, slots] -> {item_id, decode_slots(slots)} end)
  end

  @doc "查询角色当前装备栏 `%{slot_atom => {item_id, slots}}`。"
  @spec loadout(pos_integer()) :: %{atom() => {pos_integer(), list()}}
  def loadout(cid) when is_integer(cid) and cid > 0 do
    SQL.query!(
      Repo,
      "SELECT slot, item_id, slots FROM character_loadouts WHERE cid = $1 ORDER BY slot ASC",
      [cid]
    ).rows
    |> Map.new(fn [slot, item_id, slots_map] ->
      {String.to_existing_atom(slot), {item_id, decode_slots(slots_map)}}
    end)
  end

  @doc "查询角色施法能量账（未开户返回 nil）。"
  @spec caster_state(pos_integer()) ::
          %{energy_mj: non_neg_integer(), granted_j: float(), revision: non_neg_integer()} | nil
  def caster_state(cid) when is_integer(cid) and cid > 0 do
    caster_states([cid])[cid]
  end

  @doc "一次读取本回合所有参与人的余额与版本。未开户的角色不出现在结果中。"
  def caster_states([]), do: %{}

  def caster_states(cids) do
    SQL.query!(
      Repo,
      """
      SELECT cid, energy_mj, granted_j, revision FROM character_caster_state WHERE cid = ANY($1)
      """,
      [cids]
    ).rows
    |> Map.new(fn [cid, energy, granted, rev] ->
      {cid, %{energy_mj: energy, granted_j: granted, revision: rev}}
    end)
  end

  @doc "独立结算。进图时允许按锁内实发额在同一事务追加热账，回调不得对外发布。"
  def apply_caster_changes(key, changes, append \\ fn _ -> :ok end) do
    Repo.transaction(fn ->
      {:ok, result} = apply_caster_changes_in_tx(key, changes)

      unless result.replayed do
        case append.(result) do
          :ok -> :ok
          {:error, reason} -> Repo.rollback(reason)
        end
      end

      result
    end)
  end

  @doc "在调用方 Repo 事务中按 cid 升序结算。版本冲突、重复开户或透支回滚整笔事务。"
  def apply_caster_changes_in_tx(key, changes) do
    true = Repo.in_transaction?()

    {kind, cid, payload} =
      case changes do
        {:refill_to_capacity, cid, _} ->
          # 同一次入场跨目录更新重放也只同步余额。
          {"caster_entry", cid, %{"caster_entry" => cid}}

        accounts when map_size(accounts) > 0 ->
          digest = :crypto.hash(:sha256, :erlang.term_to_binary(accounts, [:deterministic]))
          {"caster", Enum.min(Map.keys(accounts)), %{"caster_changes" => Base.encode64(digest)}}
      end

    case claim_receipt_in_tx(key, kind, cid, payload) do
      :claimed ->
        {:ok, settle_caster(changes)}

      {:replayed, %{payload: ^payload}} ->
        case changes do
          {:refill_to_capacity, ^cid, _} ->
            balance = caster_state(cid).energy_mj
            {:ok, %{before_mj: balance, after_mj: balance, granted_mj: 0, replayed: true}}

          _ ->
            {:ok, %{replayed: true}}
        end

      {:replayed, _} ->
        Repo.rollback(:caster_key_conflict)
    end
  end

  defp settle_caster({:refill_to_capacity, cid, capacity}) do
    balance = lock_caster(cid, :current)
    grant = MmoContracts.CasterEnergy.refill_mj(balance, capacity)

    if balance > capacity do
      Logger.warning(
        "caster_over_capacity cid=#{cid} balance_mj=#{balance} capacity_mj=#{capacity}"
      )
    end

    write_caster(cid, balance + grant, grant)
    %{before_mj: balance, after_mj: balance + grant, granted_mj: grant, replayed: false}
  end

  defp settle_caster(changes) do
    Enum.each(Enum.sort(changes), fn {cid, %{expected_rev: expected, delta_mj: delta} = change} ->
      balance = lock_caster(cid, expected)
      if balance + delta < 0, do: Repo.rollback(:insufficient_caster_energy)
      write_caster(cid, balance + delta, Map.get(change, :granted_mj, 0))
    end)

    %{replayed: false}
  end

  defp lock_caster(cid, expected) do
    if expected in [:unopened, :current] do
      inserted =
        SQL.query!(
          Repo,
          """
          INSERT INTO character_caster_state (cid, updated_at) VALUES ($1, $2)
          ON CONFLICT (cid) DO NOTHING
          """,
          [cid, DateTime.utc_now()]
        )

      if expected == :unopened and inserted.num_rows == 0,
        do: Repo.rollback(:caster_revision_conflict)
    end

    case SQL.query!(
           Repo,
           "SELECT energy_mj, revision FROM character_caster_state WHERE cid = $1 FOR UPDATE",
           [cid]
         ).rows do
      [[balance, rev]] when expected in [:unopened, :current] or rev == expected -> balance
      _ -> Repo.rollback(:caster_revision_conflict)
    end
  end

  defp write_caster(cid, balance, grant) do
    SQL.query!(
      Repo,
      """
      UPDATE character_caster_state SET energy_mj = $2, granted_j = granted_j + $3,
        revision = revision + 1, updated_at = $4 WHERE cid = $1
      """,
      [cid, balance, grant / 1000, DateTime.utc_now()]
    )
  end

  @doc "查询角色全部已调谐信标 ID（按字典序）。"
  @spec beacon_attunements(pos_integer()) :: [String.t()]
  def beacon_attunements(cid) when is_integer(cid) and cid > 0 do
    SQL.query!(
      Repo,
      "SELECT beacon_id FROM character_beacon_attunements WHERE cid = $1 ORDER BY beacon_id ASC",
      [cid]
    ).rows
    |> Enum.map(fn [id] -> id end)
  end

  @doc "判断角色是否已调谐指定信标。"
  @spec beacon_attuned?(pos_integer(), String.t()) :: boolean()
  def beacon_attuned?(cid, beacon_id)
      when is_integer(cid) and cid > 0 and is_binary(beacon_id) and byte_size(beacon_id) > 0 do
    SQL.query!(
      Repo,
      "SELECT 1 FROM character_beacon_attunements WHERE cid = $1 AND beacon_id = $2",
      [cid, beacon_id]
    ).rows != []
  end

  @doc "按角色与 PG 游标构造尚未确认的窗口回执。"
  def pending_food_receipts do
    SQL.query!(
      Repo,
      "SELECT cid,id,receipt FROM character_food_receipts WHERE consumed=FALSE",
      []
    ).rows
    |> Enum.reduce(%{}, fn [cid, id, bin], acc ->
      put_in(acc, [Access.key(cid, %{}), id], :erlang.binary_to_term(bin, [:safe]))
    end)
  end

  @doc "查询角色尚未被 Body 确认吸收的食物回执（按 seq 升序）。"
  @spec food_receipts(pos_integer()) :: [%{seq: pos_integer(), receipt: term()}]
  def food_receipts(cid) when is_integer(cid) and cid > 0 do
    SQL.query!(
      Repo,
      "SELECT id, receipt FROM character_food_receipts WHERE cid = $1 AND consumed = FALSE ORDER BY id ASC",
      [cid]
    ).rows
    |> Enum.map(fn [seq, bin] ->
      %{seq: seq, receipt: :erlang.binary_to_term(bin, [:safe])}
    end)
  end

  @doc "查询蓝图商业授权状态及指定角色是否已获授权。"
  @spec prefab_license_status(binary(), pos_integer()) :: map() | {:error, :unknown_prefab}
  def prefab_license_status(definition_id, cid)
      when is_binary(definition_id) and byte_size(definition_id) > 0 and is_integer(cid) and
             cid > 0 do
    case SQL.query!(
           Repo,
           """
           SELECT l.owner_cid, l.mode, l.price,
                  EXISTS(
                    SELECT 1 FROM prefab_license_holders h
                    WHERE h.definition_id = l.definition_id AND h.holder_cid = $2
                  )
           FROM prefab_licenses l
           WHERE l.definition_id = $1
           """,
           [definition_id, cid]
         ).rows do
      [[owner_cid, mode, price, held?]] ->
        mode_atom = String.to_existing_atom(mode)

        %{
          owner: owner_cid,
          mode: mode_atom,
          price: price,
          licensed: owner_cid == cid or mode_atom == :public_free or held?
        }

      [] ->
        {:error, :unknown_prefab}
    end
  end

  @doc "检查角色是否有权放置指定蓝图。"
  @spec prefab_authorized?(binary(), pos_integer()) :: boolean()
  def prefab_authorized?(definition_id, cid) do
    case prefab_license_status(definition_id, cid) do
      %{licensed: true} -> true
      _ -> false
    end
  end

  # ---- 幂等供给与单库 ACID 结算 ----

  @doc "幂等向角色投放材料（供系统奖励、野怪掉落、测试夹具与迁移复用）。"
  @spec supply_materials(pos_integer(), String.t(), %{pos_integer() => pos_integer()}, keyword()) ::
          {:ok, map()} | {:error, term()}
  def supply_materials(cid, idempotency_key, materials, opts \\ [])
      when is_integer(cid) and cid > 0 and is_binary(idempotency_key) and
             byte_size(idempotency_key) > 0 and is_map(materials) do
    kind = Keyword.get(opts, :kind, "material_supply")

    if map_size(materials) == 0 or
         not Enum.all?(materials, fn {m, u} ->
           is_integer(m) and m > 0 and is_integer(u) and u > 0
         end) do
      {:error, :invalid_material_supply}
    else
      transfers =
        Enum.map(materials, fn {m, u} -> %{from: :system, to: cid, asset: {:material, m, u}} end)

      Repo.transaction(fn ->
        case claim_receipt_in_tx(idempotency_key, kind, cid, %{
               "materials" => encode_int_map(materials)
             }) do
          {:replayed, existing} ->
            %{status: existing.status, revision: existing.revision, replayed: true}

          :claimed ->
            case apply_transfers_in_tx(transfers) do
              {:ok, _revoked} ->
                %{status: "committed", revision: 1, replayed: false}

              {:error, reason} ->
                Repo.rollback(reason)
            end
        end
      end)
    end
  end

  @doc """
  单库 ACID 原子结算：在同一个 PostgreSQL 事务内完成幂等占位、材料/相态/物品划转、
  归零物品装备吊销及货币复式记账（`DataService.Economy.post_in_tx/4`）。

  彻底替代旧版跨 World Escrow + Reconciler Saga，无中间托管态、无孤儿资金、无刷料窗口。
  """
  @spec settle_atomic(map()) :: {:ok, map()} | {:error, term()}
  def settle_atomic(req) when is_map(req) do
    with {:ok, spec} <- normalize_settlement(req) do
      Repo.transaction(fn ->
        payload = %{
          "kind" => spec.kind,
          "scene_id" => spec.scene_id,
          "payer_cid" => spec.payer_cid,
          "payee_cid" => spec.payee_cid,
          "gross_currency" => spec.gross_currency,
          "tax_currency" => spec.tax_currency,
          "meta" => spec.meta
        }

        receipt_cid = receipt_cid_for(spec)

        case claim_receipt_in_tx(spec.settlement_id, spec.kind, receipt_cid, payload) do
          {:replayed, existing} ->
            %{
              settlement_id: spec.settlement_id,
              status: existing.status,
              revision: existing.revision,
              world_seq: existing.revision,
              replayed: true,
              revoked_cids: [],
              payload: existing.payload
            }

          :claimed ->
            revoked_cids =
              case apply_transfers_in_tx(spec.transfers) do
                {:ok, revoked} -> revoked
                {:error, reason} -> Repo.rollback(reason)
              end

            tx_id =
              if spec.gross_currency > 0 do
                net = spec.gross_currency - spec.tax_currency

                entries =
                  [{{:character, spec.payer_cid}, -spec.gross_currency}] ++
                    if(net > 0, do: [{{:character, spec.payee_cid}, net}], else: []) ++
                    if(spec.tax_currency > 0,
                      do: [{{:system, :sink}, spec.tax_currency}],
                      else: []
                    )

                with {:ok, normalized} <- Contract.validate_entries(entries),
                     {:ok, tx} <-
                       Economy.post_in_tx(
                         "settlement:#{spec.settlement_id}",
                         spec.kind,
                         normalized,
                         Map.merge(spec.meta, %{
                           settlement_id: spec.settlement_id,
                           scene_id: spec.scene_id,
                           tax_currency: spec.tax_currency
                         })
                       ) do
                  tx.tx_id
                else
                  {:error, reason} -> Repo.rollback(reason)
                end
              else
                1
              end

            SQL.query!(
              Repo,
              "UPDATE character_asset_receipts SET revision = $2, updated_at = $3 WHERE idempotency_key = $1",
              [spec.settlement_id, tx_id, DateTime.utc_now()]
            )

            %{
              settlement_id: spec.settlement_id,
              status: "committed",
              revision: tx_id,
              world_seq: tx_id,
              replayed: false,
              revoked_cids: revoked_cids,
              payload: payload
            }
        end
      end)
    end
  end

  @doc "单库 ACID 购买预制件蓝图授权：锁定蓝图行、校验价格/模式/未重复购买、写持有人并同事务记账。"
  @spec settle_prefab_license_atomic(map()) :: {:ok, map()} | {:error, term()}
  def settle_prefab_license_atomic(%{
        settlement_id: sid,
        scene_id: scene_id,
        definition_id: def_id,
        payer_cid: buyer_cid,
        gross_currency: price,
        tax_bps: tax_bps
      })
      when is_binary(sid) and byte_size(sid) > 0 and is_integer(scene_id) and scene_id > 0 and
             is_binary(def_id) and byte_size(def_id) > 0 and is_integer(buyer_cid) and
             buyer_cid > 0 and is_integer(price) and price >= 0 and is_integer(tax_bps) and
             tax_bps >= 0 do
    Repo.transaction(fn ->
      now = DateTime.utc_now()

      case claim_receipt_in_tx(sid, "prefab_license", buyer_cid, %{
             "definition_id" => Base.encode64(def_id),
             "scene_id" => scene_id,
             "payer_cid" => buyer_cid,
             "gross_currency" => price
           }) do
        {:replayed, existing} ->
          p = existing.payload

          if p["definition_id"] == Base.encode64(def_id) and p["payer_cid"] == buyer_cid and
               p["gross_currency"] == price and p["scene_id"] == scene_id do
            %{
              settlement_id: sid,
              definition_id: def_id,
              buyer_cid: buyer_cid,
              owner_cid: p["payee_cid"],
              price: price,
              fee: p["tax_currency"],
              net: price - p["tax_currency"],
              revision: existing.revision,
              world_seq: existing.revision,
              replayed: true
            }
          else
            Repo.rollback(:purchase_conflict)
          end

        :claimed ->
          case SQL.query!(
                 Repo,
                 "SELECT owner_cid, mode, price FROM prefab_licenses WHERE definition_id = $1 FOR UPDATE",
                 [def_id]
               ).rows do
            [] ->
              Repo.rollback(:unknown_prefab)

            [[owner_cid, mode, current_price]] ->
              cond do
                mode == "public_free" ->
                  Repo.rollback(:prefab_is_free)

                mode != "licensed_royalty" ->
                  Repo.rollback(:prefab_not_for_sale)

                owner_cid == buyer_cid ->
                  Repo.rollback(:self_trade_not_allowed)

                current_price != price ->
                  Repo.rollback(:price_changed)

                true ->
                  inserted =
                    SQL.query!(
                      Repo,
                      """
                      INSERT INTO prefab_license_holders (definition_id, holder_cid, granted_at)
                      VALUES ($1, $2, $3)
                      ON CONFLICT (definition_id, holder_cid) DO NOTHING
                      RETURNING holder_cid
                      """,
                      [def_id, buyer_cid, now]
                    ).rows

                  if inserted == [] do
                    Repo.rollback(:already_licensed)
                  end

                  {:ok, %{fee: fee, net: net}} = Contract.fee_and_net(price, tax_bps)

                  tx_id =
                    if price > 0 do
                      entries =
                        [{{:character, buyer_cid}, -price}] ++
                          if(net > 0, do: [{{:character, owner_cid}, net}], else: []) ++
                          if(fee > 0, do: [{{:system, :sink}, fee}], else: [])

                      with {:ok, normalized} <- Contract.validate_entries(entries),
                           {:ok, tx} <-
                             Economy.post_in_tx(
                               "settlement:#{sid}",
                               "prefab_license",
                               normalized,
                               %{
                                 settlement_id: sid,
                                 scene_id: scene_id,
                                 definition_id: Base.encode64(def_id)
                               }
                             ) do
                        tx.tx_id
                      else
                        {:error, reason} -> Repo.rollback(reason)
                      end
                    else
                      1
                    end

                  full_payload = %{
                    "definition_id" => Base.encode64(def_id),
                    "scene_id" => scene_id,
                    "payer_cid" => buyer_cid,
                    "payee_cid" => owner_cid,
                    "gross_currency" => price,
                    "tax_currency" => fee
                  }

                  SQL.query!(
                    Repo,
                    "UPDATE character_asset_receipts SET payload = $2, revision = $3, updated_at = $4 WHERE idempotency_key = $1",
                    [sid, full_payload, tx_id, now]
                  )

                  %{
                    settlement_id: sid,
                    definition_id: def_id,
                    buyer_cid: buyer_cid,
                    owner_cid: owner_cid,
                    price: price,
                    fee: fee,
                    net: net,
                    revision: tx_id,
                    world_seq: tx_id,
                    replayed: false
                  }
              end
          end
      end
    end)
  end

  # ---- 地形↔背包幂等桥接（预扣 / 入账 / 退款） ----

  @doc "地形消耗（建造/放置/施法）前在 PG 原子预扣材料、物品或施法能量；同 `idempotency_key` 重放幂等。"
  @spec debit_for_terrain(pos_integer(), String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def debit_for_terrain(cid, idempotency_key, cost, opts \\ [])
      when is_integer(cid) and cid > 0 and is_binary(idempotency_key) and
             byte_size(idempotency_key) > 0 and is_map(cost) do
    kind = Keyword.get(opts, :kind, "terrain_debit")
    materials = Map.get(cost, :materials, %{})
    items = Map.get(cost, :items, [])
    energy_mj = Map.get(cost, :energy_mj, 0)

    stored = %{
      "cid" => cid,
      "materials" => encode_int_map(materials),
      "items" => encode_item_deltas(items),
      "energy_mj" => energy_mj
    }

    Repo.transaction(fn ->
      case claim_receipt_in_tx(idempotency_key, kind, cid, stored) do
        {:replayed, %{status: "refunded"}} ->
          Repo.rollback(:receipt_already_refunded)

        {:replayed, existing} ->
          %{status: existing.status, revision: existing.revision, replayed: true}

        :claimed ->
          transfers =
            Enum.map(materials, fn {m, u} ->
              %{from: cid, to: :system, asset: {:material, m, u}}
            end) ++
              Enum.map(items, fn {{id, slots}, c} ->
                %{from: cid, to: :system, asset: {:item, id, slots, c}}
              end)

          revoked =
            case apply_transfers_in_tx(transfers) do
              {:ok, r} -> r
              {:error, reason} -> Repo.rollback(reason)
            end

          if energy_mj > 0 do
            case adjust_caster_energy_in_tx(cid, -energy_mj) do
              {:ok, _} -> :ok
              {:error, reason} -> Repo.rollback(reason)
            end
          end

          %{status: "committed", revision: 1, replayed: false, revoked_cids: revoked}
      end
    end)
  end

  @doc "地形产出（采集/挖掘/合成产出）的幂等入账。"
  @spec credit_from_terrain(pos_integer(), String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def credit_from_terrain(cid, idempotency_key, produced, opts \\ [])
      when is_integer(cid) and cid > 0 and is_binary(idempotency_key) and
             byte_size(idempotency_key) > 0 and is_map(produced) do
    kind = Keyword.get(opts, :kind, "terrain_credit")
    materials = Map.get(produced, :materials, %{})
    items = Map.get(produced, :items, [])
    energy_mj = Map.get(produced, :energy_mj, 0)

    stored = %{
      "cid" => cid,
      "materials" => encode_int_map(materials),
      "items" => encode_item_deltas(items),
      "energy_mj" => energy_mj
    }

    Repo.transaction(fn ->
      case claim_receipt_in_tx(idempotency_key, kind, cid, stored) do
        {:replayed, existing} ->
          %{status: existing.status, revision: existing.revision, replayed: true}

        :claimed ->
          transfers =
            Enum.map(materials, fn {m, u} ->
              %{from: :system, to: cid, asset: {:material, m, u}}
            end) ++
              Enum.map(items, fn {{id, slots}, c} ->
                %{from: :system, to: cid, asset: {:item, id, slots, c}}
              end)

          case apply_transfers_in_tx(transfers) do
            {:ok, _} -> :ok
            {:error, reason} -> Repo.rollback(reason)
          end

          if energy_mj > 0 do
            case adjust_caster_energy_in_tx(cid, energy_mj) do
              {:ok, _} -> :ok
              {:error, reason} -> Repo.rollback(reason)
            end
          end

          %{status: "committed", revision: 1, replayed: false}
      end
    end)
  end

  @doc "地形提交被拒时，按原 `idempotency_key` 幂等全额退还此前预扣的材料、物品与施法能量。"
  @spec refund_terrain_receipt(String.t()) :: {:ok, map()} | {:error, term()}
  def refund_terrain_receipt(idempotency_key)
      when is_binary(idempotency_key) and byte_size(idempotency_key) > 0 do
    Repo.transaction(fn ->
      case SQL.query!(
             Repo,
             "SELECT cid, status, payload, revision FROM character_asset_receipts WHERE idempotency_key = $1 FOR UPDATE",
             [idempotency_key]
           ).rows do
        [] ->
          Repo.rollback(:receipt_not_found)

        [[_cid, "refunded", _payload, rev]] ->
          %{status: "refunded", revision: rev, replayed: true}

        [[cid, "committed", payload, rev]] ->
          materials = decode_int_map(Map.get(payload, "materials", %{}))
          items = decode_item_deltas(Map.get(payload, "items", []))
          energy_mj = Map.get(payload, "energy_mj", 0)

          transfers =
            Enum.map(materials, fn {m, u} ->
              %{from: :system, to: cid, asset: {:material, m, u}}
            end) ++
              Enum.map(items, fn {{id, slots}, c} ->
                %{from: :system, to: cid, asset: {:item, id, slots, c}}
              end)

          case apply_transfers_in_tx(transfers) do
            {:ok, _} -> :ok
            {:error, reason} -> Repo.rollback(reason)
          end

          if energy_mj > 0 do
            case adjust_caster_energy_in_tx(cid, energy_mj) do
              {:ok, _} -> :ok
              {:error, reason} -> Repo.rollback(reason)
            end
          end

          SQL.query!(
            Repo,
            "UPDATE character_asset_receipts SET status = 'refunded', revision = $2, updated_at = $3 WHERE idempotency_key = $1",
            [idempotency_key, rev + 1, DateTime.utc_now()]
          )

          %{status: "refunded", revision: rev + 1, replayed: false}
      end
    end)
  end

  # ---- 装备、施法账、信标调谐、食物回执与蓝图授权设置 ----

  @doc "为角色槽位装备已持有的物品堆叠。"
  @spec set_loadout_slot(pos_integer(), atom(), pos_integer(), list()) ::
          {:ok, map()} | {:error, term()}
  def set_loadout_slot(cid, slot, item_id, slots)
      when is_integer(cid) and cid > 0 and is_atom(slot) and is_integer(item_id) and item_id > 0 and
             is_list(slots) do
    {skey, norm_slots} = slots_key(slots)
    slot_str = Atom.to_string(slot)
    now = DateTime.utc_now()

    Repo.transaction(fn ->
      case SQL.query!(
             Repo,
             "SELECT count FROM character_items WHERE cid = $1 AND item_id = $2 AND slots_key = $3 FOR UPDATE",
             [cid, item_id, skey]
           ).rows do
        [[count]] when count > 0 ->
          SQL.query!(
            Repo,
            """
            INSERT INTO character_loadouts (cid, slot, item_id, slots_key, slots, updated_at)
            VALUES ($1, $2, $3, $4, $5, $6)
            ON CONFLICT (cid, slot) DO UPDATE
              SET item_id = EXCLUDED.item_id, slots_key = EXCLUDED.slots_key,
                  slots = EXCLUDED.slots, updated_at = EXCLUDED.updated_at
            """,
            [cid, slot_str, item_id, skey, encode_slots(norm_slots), now]
          )

          %{cid: cid, slot: slot, item_id: item_id, slots: norm_slots}

        _ ->
          Repo.rollback(:insufficient_item)
      end
    end)
  end

  @doc "清空角色指定装备槽。"
  @spec clear_loadout_slot(pos_integer(), atom()) :: :ok
  def clear_loadout_slot(cid, slot) when is_integer(cid) and cid > 0 and is_atom(slot) do
    SQL.query!(
      Repo,
      "DELETE FROM character_loadouts WHERE cid = $1 AND slot = $2",
      [cid, Atom.to_string(slot)]
    )

    :ok
  end

  @doc "清空角色全部装备槽。"
  @spec clear_loadout(pos_integer()) :: :ok
  def clear_loadout(cid) when is_integer(cid) and cid > 0 do
    SQL.query!(Repo, "DELETE FROM character_loadouts WHERE cid = $1", [cid])
    :ok
  end

  @doc "幂等为角色开户施法能量账（已存在则直接返回现值，不重复充能）。"
  @spec ensure_caster_state(pos_integer(), non_neg_integer(), float()) ::
          {:ok, map()} | {:error, term()}
  def ensure_caster_state(cid, initial_energy_mj, granted_j \\ 0.0)
      when is_integer(cid) and cid > 0 and is_integer(initial_energy_mj) and
             initial_energy_mj >= 0 and is_number(granted_j) do
    now = DateTime.utc_now()

    Repo.transaction(fn ->
      SQL.query!(
        Repo,
        """
        INSERT INTO character_caster_state (cid, energy_mj, granted_j, revision, updated_at)
        VALUES ($1, $2, $3, 1, $4)
        ON CONFLICT (cid) DO NOTHING
        """,
        [cid, initial_energy_mj, granted_j * 1.0, now]
      )

      [[energy_mj, gj, rev]] =
        SQL.query!(
          Repo,
          "SELECT energy_mj, granted_j, revision FROM character_caster_state WHERE cid = $1",
          [cid]
        ).rows

      %{energy_mj: energy_mj, granted_j: gj, revision: rev}
    end)
  end

  @doc "登记角色调谐指定信标（幂等）。"
  @spec attune_beacon(pos_integer(), String.t()) :: :ok
  def attune_beacon(cid, beacon_id)
      when is_integer(cid) and cid > 0 and is_binary(beacon_id) and byte_size(beacon_id) > 0 do
    SQL.query!(
      Repo,
      """
      INSERT INTO character_beacon_attunements (cid, beacon_id, attuned_at)
      VALUES ($1, $2, $3)
      ON CONFLICT (cid, beacon_id) DO NOTHING
      """,
      [cid, beacon_id, DateTime.utc_now()]
    )

    :ok
  end

  @doc "幂等写入一条待身体吸收的食物/消耗品回执，返回单调 `seq`。"
  @spec record_food_receipt(pos_integer(), String.t(), term()) :: {:ok, pos_integer()}
  def record_food_receipt(cid, idempotency_key, receipt)
      when is_integer(cid) and cid > 0 and is_binary(idempotency_key) and
             byte_size(idempotency_key) > 0 do
    Repo.transaction(fn -> insert_food(cid, idempotency_key, receipt) end)
  end

  # 同一角色的回执按提交顺序分配游标，避免晚提交的小 id 被更大的确认游标越过。
  defp insert_food(cid, key, receipt) do
    SQL.query!(Repo, "SELECT pg_advisory_xact_lock($1::bigint)", [cid])

    case SQL.query!(
           Repo,
           """
           INSERT INTO character_food_receipts (cid, idempotency_key, receipt, consumed, inserted_at)
           VALUES ($1, $2, $3, FALSE, now())
           ON CONFLICT (idempotency_key) DO NOTHING RETURNING id
           """,
           [cid, key, :erlang.term_to_binary(receipt)]
         ).rows do
      [[id]] ->
        id

      [] ->
        [[id]] =
          SQL.query!(
            Repo,
            "SELECT id FROM character_food_receipts WHERE cid=$1 AND idempotency_key=$2",
            [cid, key]
          ).rows

        id
    end
  end

  @doc "确认角色已吸收 `id <= up_to_seq` 的全部食物回执。"
  @spec ack_food_receipts(pos_integer(), pos_integer()) :: :ok
  def ack_food_receipts(cid, up_to_seq)
      when is_integer(cid) and cid > 0 and is_integer(up_to_seq) and up_to_seq > 0 do
    SQL.query!(
      Repo,
      "UPDATE character_food_receipts SET consumed = TRUE WHERE cid = $1 AND id <= $2 AND consumed = FALSE",
      [cid, up_to_seq]
    )

    :ok
  end

  @doc "幂等登记新发布蓝图的默认免费归属（已存在不覆写）。"
  @spec ensure_prefab_license(binary(), pos_integer()) :: :ok
  def ensure_prefab_license(definition_id, owner_cid)
      when is_binary(definition_id) and byte_size(definition_id) > 0 and is_integer(owner_cid) and
             owner_cid > 0 do
    SQL.query!(
      Repo,
      """
      INSERT INTO prefab_licenses (definition_id, owner_cid, mode, price, updated_at)
      VALUES ($1, $2, 'public_free', 0, $3)
      ON CONFLICT (definition_id) DO NOTHING
      """,
      [definition_id, owner_cid, DateTime.utc_now()]
    )

    :ok
  end

  @doc "按完整定义闭包校验蓝图商业授权：所有在库收费蓝图均须已向该角色授权。"
  @spec prefab_authorized_closure?([binary()], pos_integer()) :: boolean()
  def prefab_authorized_closure?([], _cid), do: true

  def prefab_authorized_closure?(closure_ids, cid)
      when is_list(closure_ids) and is_integer(cid) and cid > 0 do
    rows =
      SQL.query!(
        Repo,
        """
        SELECT l.definition_id
        FROM prefab_licenses l
        WHERE l.definition_id = ANY($1::bytea[])
          AND l.mode <> 'public_free'
          AND l.owner_cid <> $2
          AND NOT EXISTS (
            SELECT 1 FROM prefab_license_holders h
            WHERE h.definition_id = l.definition_id AND h.holder_cid = $2
          )
        LIMIT 1
        """,
        [closure_ids, cid]
      ).rows

    rows == []
  end

  @doc "单库 PG ACID 制作物品：同事务扣减配方材料并增加目标堆叠数量，返回最新堆叠数量。"
  @spec craft_item_atomic(
          pos_integer(),
          %{pos_integer() => pos_integer()},
          pos_integer(),
          list(),
          pos_integer()
        ) ::
          {:ok, pos_integer()} | {:error, term()}
  def craft_item_atomic(cid, material_costs, item_id, slots, count)
      when is_integer(cid) and cid > 0 and is_map(material_costs) and is_integer(item_id) and
             item_id > 0 and is_list(slots) and is_integer(count) and count > 0 do
    transfers =
      Enum.map(material_costs, fn {mat, units} ->
        %{from: cid, to: :system, asset: {:material, mat, units}}
      end) ++ [%{from: :system, to: cid, asset: {:item, item_id, slots, count}}]

    {skey, _norm} = slots_key(slots)

    Repo.transaction(fn ->
      case apply_transfers_in_tx(transfers) do
        {:ok, _} ->
          [[new_count]] =
            SQL.query!(
              Repo,
              "SELECT count FROM character_items WHERE cid = $1 AND item_id = $2 AND slots_key = $3",
              [cid, item_id, skey]
            ).rows

          new_count

        {:error, reason} ->
          Repo.rollback(reason)
      end
    end)
  end

  @doc "单库 PG ACID 消费一件消耗品并落盘待身体吸收回执（返回 seq、余量与因归零吊销的角色列表）。"
  @spec consume_item_atomic(pos_integer(), pos_integer(), list(), String.t(), term()) ::
          {:ok,
           %{
             seq: pos_integer(),
             remaining_count: non_neg_integer(),
             revoked_cids: [pos_integer()]
           }}
          | {:error, term()}
  def consume_item_atomic(cid, item_id, slots, idempotency_key, pending_receipt)
      when is_integer(cid) and cid > 0 and is_integer(item_id) and item_id > 0 and
             is_list(slots) and is_binary(idempotency_key) and byte_size(idempotency_key) > 0 do
    {skey, _norm} = slots_key(slots)

    Repo.transaction(fn ->
      revoked =
        case apply_transfers_in_tx([%{from: cid, to: :system, asset: {:item, item_id, slots, 1}}]) do
          {:ok, r} -> r
          {:error, reason} -> Repo.rollback(reason)
        end

      [[remaining]] =
        SQL.query!(
          Repo,
          "SELECT count FROM character_items WHERE cid = $1 AND item_id = $2 AND slots_key = $3",
          [cid, item_id, skey]
        ).rows

      seq = insert_food(cid, idempotency_key, pending_receipt)
      %{seq: seq, remaining_count: remaining, revoked_cids: revoked}
    end)
  end

  @doc "换版时每种在持相态材料只取一行，用于核对材料定义。"
  def held_phase_materials do
    SQL.query!(
      Repo,
      """
      SELECT DISTINCT ON (material) cid, material, balance, phase_energy, phase_units, revision, phase_present
      FROM character_materials WHERE balance > 0 AND phase_present
      ORDER BY material, cid
      """,
      []
    ).rows
    |> material_projection()
  end

  @doc "一次读取指定角色的材料与相态，版本供日志提交时核对。"
  def material_snapshot(cids) do
    SQL.query!(
      Repo,
      "SELECT cid, material, balance, phase_energy, phase_units, revision, phase_present FROM character_materials WHERE cid = ANY($1::bigint[])",
      [cids]
    ).rows
    |> material_projection()
  end

  defp material_projection(rows) do
    %{
      material_balances: Map.new(rows, fn [cid, mat, bal, _, _, _, _] -> {{cid, mat}, bal} end),
      phase_inventory:
        for(
          [cid, mat, _, pe, pu, _, true] <- rows,
          into: %{},
          do: {{cid, mat}, {pe, pu}}
        ),
      material_versions: Map.new(rows, fn [cid, mat, _, _, _, rev, _] -> {{cid, mat}, rev} end)
    }
  end

  @doc "加载单角色本轮资产快照。"
  @spec character_snapshot(pos_integer()) :: map()
  def character_snapshot(cid) when is_integer(cid) and cid > 0 do
    snapshot = material_snapshot([cid])

    items =
      SQL.query!(
        Repo,
        "SELECT item_id, slots, count FROM character_items WHERE cid = $1 AND count > 0",
        [cid]
      ).rows
      |> Map.new(fn [item_id, slots_map, count] ->
        {{cid, {item_id, decode_slots(slots_map)}}, count}
      end)

    loadout = loadout(cid)
    beacons = beacon_attunements(cid)

    %{
      cid: cid,
      material_balances: snapshot.material_balances,
      phase_inventory: snapshot.phase_inventory,
      material_versions: snapshot.material_versions,
      item_balances: items,
      equipped_loadouts: if(map_size(loadout) > 0, do: %{cid => loadout}, else: %{}),
      beacon_attunements: if(beacons != [], do: %{cid => beacons}, else: %{})
    }
  end

  @doc "在同一连接内锁定受影响的材料行，结算并追加日志；版本冲突和日志拒绝均撤销整笔。"
  def commit_terrain(cid, key, deltas, versions, append) do
    Repo.transaction(fn ->
      case settle_terrain(cid, key, deltas, versions) do
        %{replayed: true, supply_seq: _} = replay ->
          replay

        %{replayed: true} ->
          Repo.rollback(:terrain_already_committed)

        result ->
          case append.() do
            :ok -> result
            {:error, reason} -> Repo.rollback(reason)
          end
      end
    end)
  end

  defp lock_materials(_, _, nil), do: :ok

  defp lock_materials(cid, deltas, versions) do
    mats = Map.keys(deltas.material_deltas) ++ Map.keys(deltas.phase_updates)

    for mat <- Enum.sort(Enum.uniq(mats)) do
      SQL.query!(
        Repo,
        "INSERT INTO character_materials (cid, material, updated_at) VALUES ($1,$2,now()) ON CONFLICT DO NOTHING",
        [cid, mat]
      )

      [[rev]] =
        SQL.query!(
          Repo,
          "SELECT revision FROM character_materials WHERE cid=$1 AND material=$2 FOR UPDATE",
          [cid, mat]
        ).rows

      if rev != Map.get(versions, {cid, mat}, 0), do: Repo.rollback(:stale_character_material)
    end
  end

  @doc "按确定性交易身份幂等落盘角色资产增量。"
  @spec apply_terrain_deltas(pos_integer(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def apply_terrain_deltas(cid, idempotency_key, deltas)
      when is_integer(cid) and cid > 0 and is_binary(idempotency_key) and
             byte_size(idempotency_key) > 0 and is_map(deltas) do
    Repo.transaction(fn -> settle_terrain(cid, idempotency_key, deltas, nil) end)
  end

  defp settle_terrain(cid, idempotency_key, deltas, versions) do
    mat_deltas = Map.get(deltas, :material_deltas, %{})
    phase_updates = Map.get(deltas, :phase_updates, %{})
    item_deltas = Map.get(deltas, :item_deltas, %{})
    attuned_beacons = Map.get(deltas, :attuned_beacons, [])
    food_receipts = Map.get(deltas, :food_receipts, [])

    if mat_deltas == %{} and phase_updates == %{} and item_deltas == %{} and
         attuned_beacons == [] and
         food_receipts == [] do
      %{replayed: false, revoked_cids: []}
    else
      now = DateTime.utc_now()

      {kind, payload} =
        case deltas do
          %{supply_seq: seq} ->
            {"material_supply", %{"materials" => encode_int_map(mat_deltas), "seq" => seq}}

          _ ->
            {"terrain_sync", %{"cid" => cid}}
        end

      case claim_receipt_in_tx(idempotency_key, kind, cid, payload) do
        {:replayed, %{payload: existing}} when kind == "material_supply" ->
          if existing["materials"] != payload["materials"],
            do: Repo.rollback(:material_supply_conflict)

          %{replayed: true, supply_seq: existing["seq"]}

        {:replayed, _} ->
          %{replayed: true, revoked_cids: []}

        :claimed ->
          lock_materials(cid, deltas, versions)

          unless Enum.all?(phase_updates, fn
                   {_, {e, u}} when is_number(e) and is_number(u) and u >= 0 and u == u * 1.0 ->
                     true

                   _ ->
                     false
                 end),
                 do: Repo.rollback(:invalid_phase_inventory)

          mat_transfers =
            Enum.flat_map(mat_deltas, fn
              {mat, delta} when delta > 0 ->
                [%{from: :system, to: cid, asset: {:material, mat, delta}}]

              {mat, delta} when delta < 0 ->
                [%{from: cid, to: :system, asset: {:material, mat, -delta}}]

              _ ->
                []
            end)

          item_transfers =
            Enum.flat_map(item_deltas, fn
              {{item_id, slots}, delta} when delta > 0 ->
                [%{from: :system, to: cid, asset: {:item, item_id, slots, delta}}]

              {{item_id, slots}, delta} when delta < 0 ->
                [%{from: cid, to: :system, asset: {:item, item_id, slots, -delta}}]

              _ ->
                []
            end)

          revoked =
            case apply_transfers_in_tx(mat_transfers ++ item_transfers) do
              {:ok, r} -> r
              {:error, reason} -> Repo.rollback(reason)
            end

          Enum.each(phase_updates, fn {mat, {pe, pu}} ->
            # 结清最后一份时保留交易产生的零行，独立清空无余额的相态元数据时才删除投影。
            present = Map.has_key?(mat_deltas, mat) or pe != 0 or pu != 0

            SQL.query!(
              Repo,
              """
              INSERT INTO character_materials (cid, material, balance, phase_energy, phase_units, revision, updated_at, phase_present)
              VALUES ($1, $2, 0, $3, $4, 1, $5, $6)
              ON CONFLICT (cid, material) DO UPDATE
                SET phase_present = character_materials.balance > 0 OR EXCLUDED.phase_present,
                    phase_energy = EXCLUDED.phase_energy,
                    phase_units = EXCLUDED.phase_units, revision = character_materials.revision + 1,
                    updated_at = EXCLUDED.updated_at
              """,
              [cid, mat, pe * 1.0, pu * 1.0, now, present]
            )
          end)

          Enum.each(attuned_beacons, fn beacon_id ->
            SQL.query!(
              Repo,
              """
              INSERT INTO character_beacon_attunements (cid, beacon_id, attuned_at)
              VALUES ($1, $2, $3)
              ON CONFLICT (cid, beacon_id) DO NOTHING
              """,
              [cid, beacon_id, now]
            )
          end)

          ids =
            Enum.with_index(food_receipts, 1)
            |> Enum.map(fn {receipt, idx} ->
              insert_food(cid, "#{idempotency_key}:food:#{idx}", receipt)
            end)

          %{replayed: false, revoked_cids: revoked, food_ids: ids}
      end
    end
  end

  @doc "设置或更新蓝图商业授权模式与价格。"
  @spec set_prefab_license(binary(), pos_integer(), atom() | String.t(), non_neg_integer()) ::
          :ok | {:error, term()}
  def set_prefab_license(definition_id, owner_cid, mode, price)
      when is_binary(definition_id) and byte_size(definition_id) > 0 and is_integer(owner_cid) and
             owner_cid > 0 and is_integer(price) and price >= 0 do
    mode_str = if is_atom(mode), do: Atom.to_string(mode), else: mode

    if mode_str in @valid_license_modes do
      SQL.query!(
        Repo,
        """
        INSERT INTO prefab_licenses (definition_id, owner_cid, mode, price, updated_at)
        VALUES ($1, $2, $3, $4, $5)
        ON CONFLICT (definition_id) DO UPDATE
          SET owner_cid = EXCLUDED.owner_cid, mode = EXCLUDED.mode,
              price = EXCLUDED.price, updated_at = EXCLUDED.updated_at
        """,
        [definition_id, owner_cid, mode_str, price, DateTime.utc_now()]
      )

      :ok
    else
      {:error, :invalid_license_mode}
    end
  end

  # ---- 事务内原语（供 DataService.Market / DataService.Contracts 组合单库 ACID 事务） ----

  @doc false
  def apply_transfers_in_tx([]), do: {:ok, []}

  def apply_transfers_in_tx(transfers) when is_list(transfers) do
    now = DateTime.utc_now()
    {mat_deltas, item_deltas} = aggregate_transfers(transfers)

    with :ok <- apply_material_deltas_in_tx(mat_deltas, now),
         {:ok, zeroed_items} <- apply_item_deltas_in_tx(item_deltas, now) do
      revoked = revoke_zeroed_loadouts_in_tx(zeroed_items)
      {:ok, revoked}
    end
  end

  @doc false
  def adjust_caster_energy_in_tx(cid, delta_mj) when is_integer(cid) and is_integer(delta_mj) do
    next = lock_caster(cid, :current) + delta_mj

    if next < 0 do
      {:error, :insufficient_energy}
    else
      write_caster(cid, next, 0)
      {:ok, next}
    end
  end

  # ---- 私有实现 ----

  defp claim_receipt_in_tx(key, kind, cid, payload) do
    now = DateTime.utc_now()

    case SQL.query!(
           Repo,
           """
           INSERT INTO character_asset_receipts
             (idempotency_key, kind, cid, status, payload, revision, inserted_at, updated_at)
           VALUES ($1, $2, $3, 'committed', $4, 1, $5, $5)
           ON CONFLICT (idempotency_key) DO NOTHING
           RETURNING idempotency_key
           """,
           [key, kind, cid, payload, now]
         ).rows do
      [[_]] ->
        :claimed

      [] ->
        [[status, existing_payload, rev]] =
          SQL.query!(
            Repo,
            "SELECT status, payload, revision FROM character_asset_receipts WHERE idempotency_key = $1",
            [key]
          ).rows

        {:replayed, %{status: status, payload: existing_payload, revision: rev}}
    end
  end

  defp aggregate_transfers(transfers) do
    Enum.reduce(transfers, {%{}, %{}}, fn
      %{from: from, to: to, asset: {:material, mat, units}}, {m_acc, i_acc} ->
        m_acc =
          if is_integer(from),
            do: Map.update(m_acc, {from, mat}, -units, &(&1 - units)),
            else: m_acc

        m_acc =
          if is_integer(to),
            do: Map.update(m_acc, {to, mat}, units, &(&1 + units)),
            else: m_acc

        {m_acc, i_acc}

      %{from: from, to: to, asset: {:item, item_id, slots, count}}, {m_acc, i_acc} ->
        {skey, norm} = slots_key(slots)

        i_acc =
          if is_integer(from),
            do:
              Map.update(i_acc, {from, item_id, skey}, {norm, -count}, fn {n, d} ->
                {n, d - count}
              end),
            else: i_acc

        i_acc =
          if is_integer(to),
            do:
              Map.update(i_acc, {to, item_id, skey}, {norm, count}, fn {n, d} ->
                {n, d + count}
              end),
            else: i_acc

        {m_acc, i_acc}
    end)
  end

  defp apply_material_deltas_in_tx(mat_deltas, now) do
    sorted =
      mat_deltas
      |> Enum.reject(fn {_k, delta} -> delta == 0 end)
      |> Enum.sort_by(fn {{cid, mat}, _} -> {cid, mat} end)

    Enum.reduce_while(sorted, :ok, fn {{cid, mat}, delta}, :ok ->
      SQL.query!(
        Repo,
        """
        INSERT INTO character_materials (cid, material, balance, phase_energy, phase_units, revision, updated_at)
        VALUES ($1, $2, 0, 0.0, 0.0, 0, $3)
        ON CONFLICT (cid, material) DO NOTHING
        """,
        [cid, mat, now]
      )

      [[cur]] =
        SQL.query!(
          Repo,
          "SELECT balance FROM character_materials WHERE cid = $1 AND material = $2 FOR UPDATE",
          [cid, mat]
        ).rows

      next = cur + delta

      if next < 0 do
        {:halt, {:error, :insufficient_material}}
      else
        SQL.query!(
          Repo,
          """
          UPDATE character_materials
          SET balance = $3, revision = revision + 1, updated_at = $4
          WHERE cid = $1 AND material = $2
          """,
          [cid, mat, next, now]
        )

        {:cont, :ok}
      end
    end)
  end

  defp apply_item_deltas_in_tx(item_deltas, now) do
    sorted =
      item_deltas
      |> Enum.reject(fn {_k, {_norm, delta}} -> delta == 0 end)
      |> Enum.sort_by(fn {k, _} -> k end)

    Enum.reduce_while(sorted, {:ok, []}, fn {{cid, item_id, skey}, {norm, delta}},
                                            {:ok, zeroed} ->
      SQL.query!(
        Repo,
        """
        INSERT INTO character_items (cid, item_id, slots_key, slots, count, revision, updated_at)
        VALUES ($1, $2, $3, $4, 0, 0, $5)
        ON CONFLICT (cid, item_id, slots_key) DO NOTHING
        """,
        [cid, item_id, skey, encode_slots(norm), now]
      )

      [[cur]] =
        SQL.query!(
          Repo,
          "SELECT count FROM character_items WHERE cid = $1 AND item_id = $2 AND slots_key = $3 FOR UPDATE",
          [cid, item_id, skey]
        ).rows

      next = cur + delta

      if next < 0 do
        {:halt, {:error, :insufficient_item}}
      else
        SQL.query!(
          Repo,
          """
          UPDATE character_items
          SET count = $4, revision = revision + 1, updated_at = $5
          WHERE cid = $1 AND item_id = $2 AND slots_key = $3
          """,
          [cid, item_id, skey, next, now]
        )

        zeroed = if next == 0, do: [{cid, item_id, skey} | zeroed], else: zeroed
        {:cont, {:ok, zeroed}}
      end
    end)
  end

  defp revoke_zeroed_loadouts_in_tx([]), do: []

  defp revoke_zeroed_loadouts_in_tx(zeroed_items) do
    zeroed_items
    |> Enum.sort()
    |> Enum.flat_map(fn {cid, item_id, skey} ->
      rows =
        SQL.query!(
          Repo,
          """
          DELETE FROM character_loadouts
          WHERE cid = $1 AND item_id = $2 AND slots_key = $3
          RETURNING cid
          """,
          [cid, item_id, skey]
        ).rows

      if rows == [], do: [], else: [cid]
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp normalize_settlement(req) do
    sid = Map.get(req, :settlement_id)
    kind = Map.get(req, :kind)
    scene_id = Map.get(req, :scene_id, 0)
    payer = Map.get(req, :payer_cid) || 0
    payee = Map.get(req, :payee_cid) || 0
    gross = Map.get(req, :gross_currency, 0)
    tax = Map.get(req, :tax_currency, 0)
    transfers = Map.get(req, :transfers, [])
    meta = Map.get(req, :meta, %{})

    cond do
      not is_binary(sid) or sid == "" ->
        {:error, :invalid_settlement}

      not is_binary(kind) or kind == "" ->
        {:error, :invalid_settlement}

      not is_integer(gross) or gross < 0 or not is_integer(tax) or tax < 0 or tax > gross ->
        {:error, :invalid_amount}

      gross > 0 and (not is_integer(payer) or payer <= 0 or not is_integer(payee) or payee <= 0) ->
        {:error, :invalid_settlement}

      gross > 0 and payer == payee ->
        {:error, :self_trade_not_allowed}

      gross == 0 and transfers == [] ->
        {:error, :empty_settlement}

      true ->
        with :ok <- Contract.validate_transfers(transfers) do
          {:ok,
           %{
             settlement_id: sid,
             kind: kind,
             scene_id: scene_id,
             payer_cid: payer,
             payee_cid: payee,
             gross_currency: gross,
             tax_currency: tax,
             transfers: transfers,
             meta: meta
           }}
        end
    end
  end

  defp receipt_cid_for(%{payer_cid: cid}) when is_integer(cid) and cid > 0, do: cid

  defp receipt_cid_for(%{transfers: transfers}) do
    Enum.find_value(transfers, 0, fn
      %{from: cid} when is_integer(cid) and cid > 0 -> cid
      %{to: cid} when is_integer(cid) and cid > 0 -> cid
      _ -> nil
    end)
  end

  defp slots_key(slots) do
    norm =
      slots
      |> Enum.map(fn {k, v} -> {to_string(k), v} end)
      |> Enum.sort()

    {:crypto.hash(:sha256, :erlang.term_to_binary(norm)), norm}
  end

  defp encode_slots(norm), do: %{"entries" => Enum.map(norm, fn {k, v} -> [k, v] end)}

  defp decode_slots(%{"entries" => entries}) when is_list(entries) do
    Enum.map(entries, fn [k, v] -> {k, v} end)
  end

  defp decode_slots(_), do: []

  defp encode_int_map(map), do: Map.new(map, fn {k, v} -> {Integer.to_string(k), v} end)
  defp decode_int_map(map), do: Map.new(map, fn {k, v} -> {String.to_integer(k), v} end)

  defp encode_item_deltas(items) do
    Enum.map(items, fn {{id, slots}, c} ->
      {_k, norm} = slots_key(slots)
      %{"item_id" => id, "slots" => encode_slots(norm), "count" => c}
    end)
  end

  defp decode_item_deltas(items) do
    Enum.map(items, fn %{"item_id" => id, "slots" => slots_map, "count" => c} ->
      {{id, decode_slots(slots_map)}, c}
    end)
  end
end
