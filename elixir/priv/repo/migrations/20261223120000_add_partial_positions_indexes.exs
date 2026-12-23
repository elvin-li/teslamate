defmodule TeslaMate.Repo.Migrations.AddPartialPositionsIndexes do
  use Ecto.Migration

  def change do
    create_if_not_exists(
      index(:positions, [:drive_id, :date],
        name: :positions_drive_id_date_btree_idx,
        where: "drive_id IS NOT NULL"
      )
    )

    create_if_not_exists(
      index(:positions, [:drive_id],
        name: :positions_missing_elev_drive_idx,
        where:
          "drive_id IS NOT NULL AND elevation IS NULL AND NOT (odometer IS NOT NULL AND ideal_battery_range_km IS NULL)"
      )
    )
  end
end
