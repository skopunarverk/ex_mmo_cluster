defmodule WorldGenesis.Domains.Auth do
  @moduledoc """
  创世正交域（Auth）：公测注册策略、一次性初始邀请批次（Genesis-Once）与初始管理员引导。
  """

  import WorldGenesis.ParseHelpers

  alias DataService.{AccountStore, Repo}

  @invite_alphabet "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"

  @doc "解析清单中的 `auth` 配置段。"
  @spec parse(term()) :: {:ok, map() | nil} | {:error, term()}
  def parse(nil), do: {:ok, nil}

  def parse(raw) when is_map(raw) do
    invite_required = fetch(raw, "invite_required", :invite_required, nil)
    admin_emails = fetch(raw, "admin_emails", :admin_emails, [])
    initial_invites = fetch(raw, "initial_invites", :initial_invites, nil)

    with :ok <- check_optional_bool(invite_required, :invite_required),
         :ok <- check_string_list(admin_emails, :admin_emails),
         {:ok, parsed_invites} <- parse_initial_invites(initial_invites) do
      {:ok,
       %{
         invite_required: invite_required,
         admin_emails: Enum.map(admin_emails, &String.trim/1),
         initial_invites: parsed_invites
       }}
    end
  end

  def parse(_), do: {:error, {:invalid_field, :auth}}

  @doc "幂等收敛注册策略、首批邀请码（按批次号只签发一次）与已有邮箱管理员授权。"
  @spec converge(map() | nil, integer()) :: map()
  def converge(nil, _now_unix), do: %{configured: false}

  def converge(auth, now_unix) do
    policy_changed =
      if is_boolean(auth.invite_required) and AccountStore.policy() != auth.invite_required do
        :ok = AccountStore.set_policy(auth.invite_required, "genesis", now_unix)
        true
      else
        false
      end

    invites_created =
      case auth.initial_invites do
        nil ->
          0

        inv ->
          existing =
            Ecto.Adapters.SQL.query!(
              Repo,
              "SELECT count(*) FROM auth_invites WHERE batch = $1",
              [inv.batch]
            ).rows

          case existing do
            [[count]] when count > 0 ->
              0

            _ ->
              expires_at =
                if is_integer(inv.ttl_days),
                  do: now_unix + inv.ttl_days * 86_400,
                  else: nil

              codes = inv.codes || for(_ <- 1..inv.count, do: random_invite_code())

              records =
                Enum.map(codes, fn code ->
                  normalized = code |> String.trim() |> String.upcase() |> String.replace("-", "")

                  %{
                    id: Ecto.UUID.generate(),
                    digest: :crypto.hash(:sha256, normalized),
                    hint: code
                  }
                end)

              :ok =
                AccountStore.create_invites(
                  records,
                  "genesis",
                  inv.batch,
                  expires_at,
                  now_unix,
                  inv.max_uses
                )

              length(records)
          end
      end

    admins_granted =
      Enum.count(auth.admin_emails, fn email ->
        normalized = email |> String.trim() |> String.downcase()

        case AccountStore.grant_admin(normalized, true, "genesis", now_unix) do
          :ok -> true
          _ -> false
        end
      end)

    %{
      configured: true,
      invite_required: AccountStore.policy(),
      policy_changed: policy_changed,
      invites_created: invites_created,
      admins_granted: admins_granted
    }
  end

  @doc "只读审计当前注册准入策略。"
  @spec audit() :: %{auth_invite_required: boolean()}
  def audit, do: %{auth_invite_required: AccountStore.policy()}

  # ---- 内部解析与邀请码生成 ----

  defp parse_initial_invites(nil), do: {:ok, nil}

  defp parse_initial_invites(raw) when is_map(raw) do
    batch = fetch(raw, "batch", :batch, nil)
    count = fetch(raw, "count", :count, 0)
    max_uses = fetch(raw, "max_uses", :max_uses, 1)
    ttl_days = fetch(raw, "ttl_days", :ttl_days, nil)
    codes = fetch(raw, "codes", :codes, nil)

    cond do
      not non_empty_string?(batch) ->
        {:error, {:invalid_field, :initial_invites_batch}}

      codes != nil and
          not (is_list(codes) and codes != [] and Enum.all?(codes, &non_empty_string?/1)) ->
        {:error, {:invalid_field, :initial_invites_codes}}

      codes == nil and not (is_integer(count) and count in 1..100) ->
        {:error, {:invalid_field, :initial_invites_count}}

      not (is_integer(max_uses) and max_uses > 0) ->
        {:error, {:invalid_field, :initial_invites_max_uses}}

      ttl_days != nil and not (is_integer(ttl_days) and ttl_days > 0) ->
        {:error, {:invalid_field, :initial_invites_ttl_days}}

      true ->
        {:ok,
         %{
           batch: String.trim(batch),
           count: if(codes, do: length(codes), else: count),
           max_uses: max_uses,
           ttl_days: ttl_days,
           codes: codes
         }}
    end
  end

  defp parse_initial_invites(_), do: {:error, {:invalid_field, :initial_invites}}

  defp random_invite_code do
    <<bits::bitstring-size(25), _::7>> = :crypto.strong_rand_bytes(4)
    code = for <<index::5 <- bits>>, into: "", do: <<:binary.at(@invite_alphabet, index)>>
    if code =~ ~r/[A-Z]/ and code =~ ~r/[2-9]/, do: code, else: random_invite_code()
  end
end
