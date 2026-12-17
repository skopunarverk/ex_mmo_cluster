defmodule DataService.Repo.Migrations.AllowAlliedStanding do
  use Ecto.Migration

  def up do
    drop(constraint(:org_standings, :standing_relation))

    create(
      constraint(:org_standings, :standing_relation,
        check: "relation IN ('allied', 'friendly', 'neutral', 'hostile')"
      )
    )
  end

  def down do
    # 已有盟友记录时拒绝有损回退。
    drop(constraint(:org_standings, :standing_relation))

    create(
      constraint(:org_standings, :standing_relation,
        check: "relation IN ('friendly', 'neutral', 'hostile')"
      )
    )
  end
end
