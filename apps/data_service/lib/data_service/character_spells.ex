defmodule DataService.CharacterSpells do
  @moduledoc """
  全局系统功能（Hello 50）：角色云端法术书（`character_spells`）与 9 格战斗技能栏
  （`character_skill_bars`）的 PostgreSQL 唯一权威持久化模块。

  不变量：
  - 所有写操作均在单事务内先获取 `pg_advisory_xact_lock(0x5350454C, cid_key)`，
    使上限（默认 24）、同角色重名检查、删咒语联动清技能栏、以及技能栏引用本角色咒语的存在性校验完全原子；
  - 法术按 `id ASC` 返回稳定顺序；
  - 技能栏要么无行（`has_skill_bar: false, skill_bar: []`），要么恰好 9 格且无重复非空格，
    每个 `kind == 3`（Mine）格子的 `spell_id` 必属于同一 `cid` 且存在于 `character_spells`。
  """
  use MmoContracts.StateClassed, class: :durable_authoritative

  import Bitwise

  alias DataService.Repo
  alias Ecto.Adapters.SQL
  alias MmoContracts.Economy

  @bigint_max 9_223_372_036_854_775_807

  @doc "创作授权成交税率，单位为基点。"
  def sales_tax_bps, do: 250

  @lock_namespace 1_397_769_548
  @default_max_spells 24
  @skill_bar_len 9

  @type spell :: %{
          spell_id: pos_integer(),
          name: String.t(),
          program: binary(),
          catalog_digest: binary(),
          updated_at_ms: non_neg_integer()
        }

  @type skill_bar_slot :: %{
          kind: 0..3,
          tool_id: non_neg_integer(),
          spell_id: non_neg_integer(),
          preset_id: String.t()
        }

  @type snapshot :: %{
          max_spells: pos_integer(),
          spells: [spell()],
          has_skill_bar: boolean(),
          skill_bar: [skill_bar_slot()]
        }

  @doc "单角色可保存的最大咒语数量（默认 24，可通过 `:data_service, :max_character_spells` 配置）。"
  @spec max_spells() :: pos_integer()
  def max_spells do
    Application.get_env(:data_service, :max_character_spells, @default_max_spells)
  end

  @doc "读取指定角色的法术书与战斗技能栏完整快照（法术按 `id ASC` 排序）。"
  @spec snapshot(pos_integer(), keyword()) :: snapshot()
  def snapshot(cid, opts \\ []) when is_integer(cid) and cid > 0 do
    repo = Keyword.get(opts, :repo, Repo)
    limit = Keyword.get(opts, :max_spells, max_spells())

    spells =
      Ecto.Adapters.SQL.query!(
        repo,
        """
        SELECT id, name, program, catalog_digest, updated_at
        FROM character_spells
        WHERE cid = $1
        ORDER BY id ASC
        """,
        [cid]
      ).rows
      |> Enum.map(&decode_spell/1)

    {has_skill_bar, skill_bar} =
      case Ecto.Adapters.SQL.query!(
             repo,
             "SELECT slots FROM character_skill_bars WHERE cid = $1",
             [cid]
           ).rows do
        [[raw_slots]] when is_list(raw_slots) and length(raw_slots) == @skill_bar_len ->
          {true, Enum.map(raw_slots, &decode_slot/1)}

        _ ->
          {false, []}
      end

    %{
      max_spells: limit,
      spells: spells,
      has_skill_bar: has_skill_bar,
      skill_bar: skill_bar
    }
  end

  @doc "为角色新建一条已保存咒语；受 `max_spells` 上限与同角色 `(cid, name)` 唯一约束保护。"
  @spec create(pos_integer(), String.t(), binary(), binary(), keyword()) ::
          {:ok, spell()} | {:error, atom()}
  def create(cid, name, program, catalog_digest, opts \\ [])
      when is_integer(cid) and cid > 0 do
    repo = Keyword.get(opts, :repo, Repo)
    limit = Keyword.get(opts, :max_spells, max_spells())
    now = Keyword.get(opts, :now, DateTime.utc_now())

    with {:ok, trimmed} <- validate_name(name),
         :ok <- validate_program(program),
         :ok <- validate_catalog_digest(catalog_digest) do
      tx_write(repo, fn ->
        lock_cid(repo, cid)

        check_capacity(repo, cid, limit, trimmed)
        insert_spell(repo, cid, trimmed, program, catalog_digest, now)
      end)
    end
  end

  @doc "更新角色已有咒语的名称、程序与目录摘要；跨角色或不存在返回 `{:error, :not_found}`。"
  @spec update(pos_integer(), integer(), String.t(), binary(), binary(), keyword()) ::
          {:ok, spell()} | {:error, atom()}
  def update(cid, spell_id, name, program, catalog_digest, opts \\ [])
      when is_integer(cid) and cid > 0 do
    repo = Keyword.get(opts, :repo, Repo)
    now = Keyword.get(opts, :now, DateTime.utc_now())

    with :ok <- validate_id(spell_id),
         {:ok, trimmed} <- validate_name(name),
         :ok <- validate_program(program),
         :ok <- validate_catalog_digest(catalog_digest) do
      tx_write(repo, fn ->
        lock_cid(repo, cid)

        case Ecto.Adapters.SQL.query!(
               repo,
               "SELECT id FROM character_spells WHERE id = $1 AND cid = $2",
               [spell_id, cid]
             ).rows do
          [] ->
            repo.rollback(:not_found)

          _ ->
            :ok
        end

        if name_taken?(repo, cid, trimmed, spell_id) do
          repo.rollback(:duplicate_name)
        end

        case Ecto.Adapters.SQL.query!(
               repo,
               """
               UPDATE character_spells
               SET name = $3, program = $4, catalog_digest = $5, updated_at = $6,
                   listed_for_sale = listed_for_sale AND program = $4 AND catalog_digest = $5,
                   sale_price = CASE WHEN program = $4 AND catalog_digest = $5 THEN sale_price ELSE 0 END
               WHERE id = $1 AND cid = $2
               RETURNING id, name, program, catalog_digest, updated_at
               """,
               [spell_id, cid, trimmed, program, catalog_digest, now]
             ).rows do
          [row] -> decode_spell(row)
          [] -> repo.rollback(:not_found)
        end
      end)
    end
  end

  @doc "删除角色咒语，并在同一事务锁内自动清空技能栏中引用该咒语的 `kind == 3` 格子。"
  @spec delete(pos_integer(), integer(), keyword()) :: :ok | {:error, :not_found}
  def delete(cid, spell_id, opts \\ []) when is_integer(cid) and cid > 0 do
    repo = Keyword.get(opts, :repo, Repo)
    now = Keyword.get(opts, :now, DateTime.utc_now())

    with :ok <- validate_id(spell_id) do
      case repo.transaction(fn ->
             lock_cid(repo, cid)

             case Ecto.Adapters.SQL.query!(
                    repo,
                    "DELETE FROM character_spells WHERE id = $1 AND cid = $2 RETURNING id",
                    [spell_id, cid]
                  ).rows do
               [] ->
                 repo.rollback(:not_found)

               _ ->
                 clear_deleted_spell_from_skill_bar(repo, cid, spell_id, now)
                 :ok
             end
           end) do
        {:ok, :ok} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc """
  保存角色 9 格战斗技能栏；传入空列表 `[]` 时删除记录以恢复默认（`has_skill_bar: false`）。
  拒绝格式非法、非空格重复或引用非本角色咒语的提交，返回 `{:error, :invalid_skill_bar}`。
  """
  @spec save_skill_bar(pos_integer(), [map() | struct()], keyword()) ::
          :ok | {:error, :invalid_skill_bar}
  def save_skill_bar(cid, slots, opts \\ []) when is_integer(cid) and cid > 0 do
    repo = Keyword.get(opts, :repo, Repo)
    now = Keyword.get(opts, :now, DateTime.utc_now())

    cond do
      slots == [] ->
        {:ok, :ok} =
          repo.transaction(fn ->
            lock_cid(repo, cid)

            Ecto.Adapters.SQL.query!(
              repo,
              "DELETE FROM character_skill_bars WHERE cid = $1",
              [cid]
            )

            :ok
          end)

        :ok

      is_list(slots) and length(slots) == @skill_bar_len ->
        with {:ok, normalized} <- normalize_and_validate_slots(slots) do
          mine_ids = for s <- normalized, s.kind == 3, do: s.spell_id
          json_slots = Enum.map(normalized, &encode_slot_json/1)

          case repo.transaction(fn ->
                 lock_cid(repo, cid)

                 if mine_ids != [] do
                   found =
                     Ecto.Adapters.SQL.query!(
                       repo,
                       "SELECT id FROM character_spells WHERE cid = $1 AND id = ANY($2::bigint[])",
                       [cid, mine_ids]
                     ).rows

                   if length(found) != length(mine_ids) do
                     repo.rollback(:invalid_skill_bar)
                   end
                 end

                 Ecto.Adapters.SQL.query!(
                   repo,
                   """
                   INSERT INTO character_skill_bars (cid, slots, updated_at)
                   VALUES ($1, $2::jsonb, $3)
                   ON CONFLICT (cid) DO UPDATE
                   SET slots = EXCLUDED.slots, updated_at = EXCLUDED.updated_at
                   """,
                   [cid, json_slots, now]
                 )

                 :ok
               end) do
            {:ok, :ok} -> :ok
            {:error, reason} -> {:error, reason}
          end
        end

      true ->
        {:error, :invalid_skill_bar}
    end
  end

  @doc "仅作者可以更新报价，下架清零。"
  def set_listing(cid, id, listed, price, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)

    with :ok <- validate_id(id),
         true <- is_boolean(listed) and price in 0..@bigint_max do
      tx_write(repo, fn ->
        lock_cid(repo, cid)
        amount = if listed, do: price, else: 0

        case SQL.query!(
               repo,
               "UPDATE character_spells SET listed_for_sale=$3,sale_price=$4 WHERE id=$1 AND cid=$2",
               [id, cid, listed, amount]
             ).num_rows do
          0 -> repo.rollback(:not_found)
          1 -> %{spell_id: id, listed_for_sale: listed, sale_price: amount}
        end
      end)
    else
      false -> {:error, :invalid_price}
      error -> error
    end
  end

  @doc "读取报价，不暴露程序。"
  def get_listing(seller, id, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)

    with :ok <- validate_id(id),
         :ok <- validate_id(seller) do
      case SQL.query!(
             repo,
             "SELECT listed_for_sale,sale_price,name FROM character_spells WHERE id=$1 AND cid=$2",
             [id, seller]
           ).rows do
        [] ->
          {:error, :not_found}

        [[listed, price, name]] ->
          {:ok,
           %{
             spell_id: id,
             seller_cid: seller,
             listed_for_sale: listed,
             sale_price: price,
             name: name
           }}
      end
    end
  end

  @doc """
  单遍转换离线导出的抄本行（含 id、listed_for_sale 和 sale_price）。不调用 Repo。
  仅 active 是迁移后的活动书，保留原主键。待确认与拒绝原稿单独归档，不占用活动书容量和名称。
  内容或摘要变更沿用 update/5 的撤单语义。下架清单只记原先在售的 id，所有清单保持输入顺序。
  """
  def migrate_catalog_records(rows, convert) do
    initial = %{active: [], migrated: [], review_required: [], rejected: [], delisted_ids: []}

    rows
    |> Enum.reduce(initial, fn row, acc ->
      case convert.(row) do
        :unchanged ->
          %{acc | active: [row | acc.active]}

        result ->
          ids = if row.listed_for_sale, do: [row.id | acc.delisted_ids], else: acc.delisted_ids
          acc = %{acc | delisted_ids: ids}
          original = %{row | listed_for_sale: false, sale_price: 0}

          case result do
            {:ok, change} ->
              migrated = %{
                original
                | program: change.program,
                  catalog_digest: change.catalog_digest
              }

              audit =
                Map.merge(migrated, %{action: change.action, old_digest: row.catalog_digest})

              %{acc | active: [migrated | acc.active], migrated: [audit | acc.migrated]}

            {:review_required, review} ->
              %{acc | review_required: [Map.put(original, :review, review) | acc.review_required]}

            {:reject, reason} ->
              %{acc | rejected: [Map.put(original, :reason, reason) | acc.rejected]}
          end
      end
    end)
    |> Map.new(fn {key, entries} -> {key, Enum.reverse(entries)} end)
  end

  @doc "核对已锁定的卖方报价与当前场景目录，必须先于扣款。"
  def check_listing(false, _, _, _, _), do: {:error, :spell_not_listed}
  def check_listing(true, actual, _, price, _) when actual != price, do: {:error, :price_changed}
  def check_listing(true, _, digest, _, digest), do: :ok
  def check_listing(true, _, _, _, _), do: {:error, :obsolete_catalog}

  @doc "按购买号重放，双方法术书、账本和收据在同一事务内交割。新单须提供当前 World 的 expected_digest。"
  def buy_listed_spell(buyer, seller, id, price, key, opts \\ []) do
    cond do
      buyer == seller ->
        {:error, :cannot_buy_own_spell}

      price not in 0..@bigint_max ->
        {:error, :invalid_price}

      not is_binary(key) or key == "" or buyer not in 1..@bigint_max or
          seller not in 1..@bigint_max ->
        {:error, :invalid_purchase}

      not match?(<<_::256>>, opts[:expected_digest]) ->
        {:error, :magic_unavailable}

      true ->
        repo = Keyword.get(opts, :repo, Repo)

        with :ok <- validate_id(id) do
          tx_write(repo, fn ->
            # 单参数锁与角色双参数锁空间独立，同号并发等待前一事务提交。
            SQL.query!(repo, "SELECT pg_advisory_xact_lock(hashtextextended($1::text, 0))", [key])

            case SQL.query!(
                   repo,
                   "SELECT buyer_cid,seller_cid,source_spell_id,price,new_spell_id,name,fee FROM spell_recipe_purchases WHERE purchase_id=$1",
                   [key]
                 ).rows do
              [] ->
                purchase(repo, buyer, seller, id, price, key, opts)

              [[^buyer, ^seller, ^id, ^price, copy, name, fee]] ->
                receipt(key, buyer, seller, id, copy, name, price, fee)

              _ ->
                repo.rollback(:purchase_id_conflict)
            end
          end)
        end
    end
  end

  defp purchase(repo, buyer, seller, id, price, key, opts) do
    lock_cid(repo, min(buyer, seller))
    lock_cid(repo, max(buyer, seller))

    case SQL.query!(
           repo,
           "SELECT id,name,program,catalog_digest,listed_for_sale,sale_price FROM character_spells WHERE id=$1 AND cid=$2 FOR SHARE",
           [id, seller]
         ).rows do
      [] ->
        repo.rollback(:not_found)

      [[_, original, program, digest, listed, actual]] ->
        case check_listing(listed, actual, digest, price, opts[:expected_digest]) do
          :ok -> :ok
          {:error, reason} -> repo.rollback(reason)
        end

        name =
          case Keyword.get(opts, :spell_name, "") do
            "" ->
              original

            raw ->
              case validate_name(raw) do
                {:ok, name} -> name
                {:error, reason} -> repo.rollback(reason)
              end
          end

        check_capacity(repo, buyer, Keyword.get(opts, :max_spells, max_spells()), name)
        {:ok, %{fee: fee, net: net}} = Economy.fee_and_net(price, sales_tax_bps())

        if price > 0 do
          entries = [
            {{:character, buyer}, -price},
            {{:character, seller}, net},
            {{:system, :sink}, fee}
          ]

          {:ok, normalized} = Economy.validate_entries(Enum.reject(entries, &(elem(&1, 1) == 0)))

          case DataService.Economy.post_in_tx(key, "spell_recipe", normalized, %{
                 source_spell_id: id
               }) do
            {:ok, %{replayed: false}} -> :ok
            {:ok, %{replayed: true}} -> repo.rollback(:purchase_id_conflict)
            {:error, reason} -> repo.rollback(reason)
          end
        end

        copy = insert_spell(repo, buyer, name, program, digest, DateTime.utc_now()).spell_id

        SQL.query!(
          repo,
          """
          INSERT INTO spell_recipe_purchases (purchase_id,buyer_cid,seller_cid,source_spell_id,new_spell_id,name,price,fee,inserted_at)
          VALUES ($1,$2,$3,$4,$5,$6,$7,$8,now())
          """,
          [key, buyer, seller, id, copy, name, price, fee]
        )

        receipt(key, buyer, seller, id, copy, name, price, fee)
    end
  end

  defp receipt(key, buyer, seller, id, copy, name, price, fee) do
    %{
      purchase_id: key,
      buyer_cid: buyer,
      seller_cid: seller,
      source_spell_id: id,
      new_spell_id: copy,
      name: name,
      price: price,
      fee: fee,
      net: price - fee
    }
  end

  defp check_capacity(repo, cid, limit, trimmed) do
    [[count]] =
      Ecto.Adapters.SQL.query!(
        repo,
        "SELECT COUNT(*)::bigint FROM character_spells WHERE cid = $1",
        [cid]
      ).rows

    if count >= limit do
      repo.rollback(:spell_limit_reached)
    end

    if name_taken?(repo, cid, trimmed, nil) do
      repo.rollback(:duplicate_name)
    end
  end

  defp insert_spell(repo, cid, trimmed, program, catalog_digest, now) do
    [row] =
      Ecto.Adapters.SQL.query!(
        repo,
        """
        INSERT INTO character_spells (cid, name, program, catalog_digest, inserted_at, updated_at)
        VALUES ($1, $2, $3, $4, $5, $5)
        RETURNING id, name, program, catalog_digest, updated_at
        """,
        [cid, trimmed, program, catalog_digest, now]
      ).rows

    decode_spell(row)
  end

  defp tx_write(repo, fun) do
    try do
      repo.transaction(fun)
    rescue
      e in Postgrex.Error ->
        case e.postgres do
          %{code: :unique_violation} -> {:error, :duplicate_name}
          _ -> reraise e, __STACKTRACE__
        end
    end
  end

  defp lock_cid(repo, cid) do
    # pg_advisory_xact_lock(int4, int4)：第二参为 int4；小 cid 用原值，64 位雪花 cid 折叠到 31 位正整数。
    key2 =
      if cid <= 2_147_483_647 do
        cid
      else
        band(bxor(bsr(cid, 32), cid), 0x7FFF_FFFF)
      end

    Ecto.Adapters.SQL.query!(repo, "SELECT pg_advisory_xact_lock($1::int4, $2::int4)", [
      @lock_namespace,
      key2
    ])
  end

  defp name_taken?(repo, cid, name, nil) do
    Ecto.Adapters.SQL.query!(
      repo,
      "SELECT 1 FROM character_spells WHERE cid = $1 AND name = $2 LIMIT 1",
      [cid, name]
    ).rows != []
  end

  defp name_taken?(repo, cid, name, exclude_id) do
    Ecto.Adapters.SQL.query!(
      repo,
      "SELECT 1 FROM character_spells WHERE cid = $1 AND name = $2 AND id <> $3 LIMIT 1",
      [cid, name, exclude_id]
    ).rows != []
  end

  defp clear_deleted_spell_from_skill_bar(repo, cid, deleted_id, now) do
    case Ecto.Adapters.SQL.query!(
           repo,
           "SELECT slots FROM character_skill_bars WHERE cid = $1 FOR UPDATE",
           [cid]
         ).rows do
      [[raw_slots]] when is_list(raw_slots) ->
        {updated_slots, changed?} =
          Enum.map_reduce(raw_slots, false, fn raw, changed ->
            slot = decode_slot(raw)

            if slot.kind == 3 and slot.spell_id == deleted_id do
              {empty_slot_json(), true}
            else
              {encode_slot_json(slot), changed}
            end
          end)

        if changed? do
          Ecto.Adapters.SQL.query!(
            repo,
            "UPDATE character_skill_bars SET slots = $2::jsonb, updated_at = $3 WHERE cid = $1",
            [cid, updated_slots, now]
          )
        end

      _ ->
        :ok
    end
  end

  defp validate_id(id) when id in 1..@bigint_max, do: :ok
  defp validate_id(_), do: {:error, :not_found}

  defp validate_name(name) when is_binary(name) do
    if String.valid?(name) do
      trimmed = String.trim(name)

      if byte_size(trimmed) in 1..64 and not has_ascii_control?(trimmed) do
        {:ok, trimmed}
      else
        {:error, :invalid_name}
      end
    else
      {:error, :invalid_name}
    end
  end

  defp validate_name(_), do: {:error, :invalid_name}

  defp validate_program(program) when is_binary(program) and byte_size(program) in 1..512, do: :ok
  defp validate_program(_), do: {:error, :invalid_program}

  defp validate_catalog_digest(<<_::binary-size(32)>>), do: :ok
  defp validate_catalog_digest(_), do: {:error, :invalid_catalog_digest}

  defp has_ascii_control?(binary) do
    Enum.any?(:binary.bin_to_list(binary), fn byte -> byte < 0x20 or byte == 0x7F end)
  end

  defp normalize_and_validate_slots(slots) do
    normalized =
      Enum.reduce_while(slots, {:ok, []}, fn raw, {:ok, acc} ->
        case normalize_slot(raw) do
          {:ok, slot} -> {:cont, {:ok, [slot | acc]}}
          :error -> {:halt, {:error, :invalid_skill_bar}}
        end
      end)

    case normalized do
      {:ok, rev} ->
        ordered = Enum.reverse(rev)

        non_empty_keys =
          ordered
          |> Enum.reject(&(&1.kind == 0))
          |> Enum.map(fn
            %{kind: 1, tool_id: id} -> {1, id}
            %{kind: 2, preset_id: id} -> {2, id}
            %{kind: 3, spell_id: id} -> {3, id}
          end)

        if length(non_empty_keys) == length(Enum.uniq(non_empty_keys)) do
          {:ok, ordered}
        else
          {:error, :invalid_skill_bar}
        end

      error ->
        error
    end
  end

  defp normalize_slot(slot) when is_map(slot) do
    kind = field(slot, :kind, "kind")
    tool_id = field(slot, :tool_id, "tool_id")
    spell_id = field(slot, :spell_id, "spell_id")
    preset_id = field(slot, :preset_id, "preset_id")

    case {kind, tool_id, spell_id, preset_id} do
      {0, 0, 0, ""} ->
        {:ok, %{kind: 0, tool_id: 0, spell_id: 0, preset_id: ""}}

      {1, tid, 0, ""} when is_integer(tid) and tid in 1..65_535 ->
        {:ok, %{kind: 1, tool_id: tid, spell_id: 0, preset_id: ""}}

      {2, 0, 0, pid} when is_binary(pid) ->
        if String.valid?(pid) and byte_size(pid) in 1..64 and not has_ascii_control?(pid) do
          {:ok, %{kind: 2, tool_id: 0, spell_id: 0, preset_id: pid}}
        else
          :error
        end

      {3, 0, sid, ""} when is_integer(sid) and sid > 0 ->
        {:ok, %{kind: 3, tool_id: 0, spell_id: sid, preset_id: ""}}

      _ ->
        :error
    end
  end

  defp normalize_slot(_), do: :error

  defp field(map, atom_key, str_key) do
    case Map.fetch(map, atom_key) do
      {:ok, value} -> value
      :error -> Map.get(map, str_key)
    end
  end

  defp decode_spell([id, name, program, catalog_digest, updated_at]) do
    %{
      spell_id: id,
      name: name,
      program: program,
      catalog_digest: catalog_digest,
      updated_at_ms: to_unix_ms(updated_at)
    }
  end

  defp to_unix_ms(%DateTime{} = dt), do: DateTime.to_unix(dt, :millisecond)

  defp to_unix_ms(%NaiveDateTime{} = ndt) do
    ndt |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix(:millisecond)
  end

  defp decode_slot(raw) when is_map(raw) do
    %{
      kind: field(raw, :kind, "kind") || 0,
      tool_id: field(raw, :tool_id, "tool_id") || 0,
      spell_id: field(raw, :spell_id, "spell_id") || 0,
      preset_id: field(raw, :preset_id, "preset_id") || ""
    }
  end

  defp encode_slot_json(slot) do
    %{
      "kind" => slot.kind,
      "tool_id" => slot.tool_id,
      "spell_id" => slot.spell_id,
      "preset_id" => slot.preset_id
    }
  end

  defp empty_slot_json do
    %{"kind" => 0, "tool_id" => 0, "spell_id" => 0, "preset_id" => ""}
  end
end
