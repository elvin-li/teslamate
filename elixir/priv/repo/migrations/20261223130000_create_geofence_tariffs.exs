defmodule TeslaMate.Repo.Migrations.CreateGeofenceTariffs do
  use Ecto.Migration

  def change do
    create table(:geofence_tariffs) do
      add :geofence_id, references(:geofences, on_delete: :delete_all), null: false
      add :label, :string, null: false, default: ""
      add :start_minute, :smallint, null: false
      add :end_minute, :smallint, null: false
      add :cost_per_kwh, :numeric, precision: 12, scale: 4, null: false
      add :days_mask, :smallint, null: false, default: 127

      timestamps()
    end

    create index(:geofence_tariffs, [:geofence_id])
  end
end
