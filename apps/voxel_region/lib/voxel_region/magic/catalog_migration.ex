defmodule VoxelRegion.Magic.CatalogMigration do
  @moduledoc """
  只供离线迁移使用。编译时按摘要固定两版 IR 规则，运行时仅转换单条抄本。
  严格解码和签名由 Program 统一执行。旧速度槽只有默认值可自动移除，作者改速只给候选。
  """
  alias VoxelRegion.Magic.{Catalog, Program}

  {old_hex, new_hex} = Catalog.migration_digests()
  old_path = Path.expand("../../../priv/magic/#{old_hex}.json", __DIR__)
  new_path = Path.expand("../../../priv/magic/#{new_hex}.json", __DIR__)
  @external_resource old_path
  @external_resource new_path
  @old_digest Base.decode16!(old_hex, case: :lower)
  @previous_v7_digests Enum.map(Catalog.previous_v7_digests(), &Base.decode16!(&1, case: :lower))
  @new_digest Base.decode16!(new_hex, case: :lower)
  @old Catalog.migration_rules_v6!(File.read!(old_path))
  current = Catalog.load(new_path)
  unless current.digest == @new_digest, do: raise(ArgumentError, "magic catalog v7: 迁移目标摘要不匹配")
  @new Map.take(current, [:limits, :symbols, :group_requires_all, :signals, :knobs])

  @doc "按原始 32 字节摘要裁决。返回 :unchanged、可直接迁移的变更、待作者确认候选或明确拒绝原因。"
  def migrate_v6_to_v7(%{catalog_digest: @new_digest}), do: :unchanged

  def migrate_v6_to_v7(%{catalog_digest: digest, program: bytes})
      when digest in @previous_v7_digests and is_binary(bytes) do
    case Program.diagnose_ir(bytes, @new) do
      {:ok, _} -> {:ok, %{action: :retag_digest, catalog_digest: @new_digest, program: bytes}}
      {:error, reason} -> {:reject, reason}
    end
  end

  def migrate_v6_to_v7(%{catalog_digest: digest}) when digest in @previous_v7_digests,
    do: {:reject, :invalid_program}

  def migrate_v6_to_v7(%{catalog_digest: @old_digest, program: bytes}) when is_binary(bytes) do
    with {:ok, program} <- Program.diagnose_ir(bytes, @old),
         {speed, candidate} = strip_speed(program),
         {:ok, _} <- Program.decode_ir(candidate, @new) do
      case speed do
        nil ->
          {:ok, %{action: :retag_digest, catalog_digest: @new_digest, program: bytes}}

        40_000 ->
          {:ok, %{action: :strip_default_speed, catalog_digest: @new_digest, program: candidate}}

        _ ->
          {:review_required,
           %{
             reason: :custom_transmit_speed,
             old_speed_mmps: speed,
             candidate_program: candidate,
             catalog_digest: @new_digest
           }}
      end
    else
      {:error, reason} -> {:reject, reason}
    end
  end

  def migrate_v6_to_v7(%{catalog_digest: @old_digest}), do: {:reject, :invalid_program}
  def migrate_v6_to_v7(_), do: {:reject, :unknown_digest}

  # v6 至多一组，〈传〉与其余运动符号互斥。保留紧凑度及所有规则的原始规范字节。
  defp strip_speed(%{groups: [%{motion: [%{id: "move.transmit"}]}]} = program) do
    offset = Program.first_motion_offset(program, @old)
    <<before::binary-size(^offset), 31::16, speed::16, rest::binary>> = program.bytes
    {speed, <<before::binary, 31::16, rest::binary>>}
  end

  defp strip_speed(program), do: {nil, program.bytes}
end
