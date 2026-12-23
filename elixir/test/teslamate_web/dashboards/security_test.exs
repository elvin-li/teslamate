defmodule TeslaMateWeb.Dashboards.SecurityTest do
  use ExUnit.Case, async: true

  alias TeslaMateWeb.Dashboards.{Engine, Security}

  test "blocks DDL, DML, private.tokens, superuser functions, and multi-statements" do
    assert {:error, _} = Security.validate_read_only_sql("DELETE FROM drives")
    assert {:error, _} = Security.validate_read_only_sql("SELECT * FROM private.tokens")
    assert {:error, _} = Security.validate_read_only_sql("SELECT /* nested /* trick */ */ pg_read_file('/etc/passwd')")
    assert {:error, _} = Security.validate_read_only_sql("SELECT 1; DROP TABLE cars")
    assert {:error, _} = Security.validate_read_only_sql("SELECT U&'\\0074okens'")
  end

  test "single-pass variable interpolation never re-expands injected variable tokens" do
    vars = %{"location" => "$car_id'; DROP TABLE drives; --", "car_id" => "99"}
    out = Security.interpolate_variables("SELECT * FROM charges WHERE address ILIKE '%$location%' AND car_id = $car_id", vars)
    assert out =~ "$car_id DROP TABLE drives "
    assert out =~ "AND car_id = 99"
    assert :ok = Security.validate_read_only_sql(out)
  end

  test "all bundled grafana/dashboards/*.json SQL targets pass read-only validation" do
    from_dt = ~U[2026-01-01 00:00:00Z]
    to_dt = ~U[2026-04-01 00:00:00Z]

    sample_vars = %{
      "car_id" => "1",
      "length_unit" => "km",
      "temp_unit" => "C",
      "pressure_unit" => "bar",
      "preferred_range" => "ideal",
      "alternative_length_unit" => "m",
      "base_url" => "",
      "geofence" => "-1",
      "min_duration" => "0",
      "min_distance" => "0",
      "cost" => "",
      "location" => "",
      "charge_type" => ["AC", "DC"],
      "period" => "month",
      "high_precision" => "0",
      "drive_id" => "1",
      "charging_process_id" => "1",
      "bucket_s" => "3600",
      "window_buckets" => "24",
      "show_ma" => "true",
      "aux" => "{}"
    }

    for meta <- Engine.list_dashboards(true) do
      {:ok, dash} = Engine.get_dashboard(meta.uid)

      for panel <- dash.panels,
          target <- panel.targets,
          String.trim(target.raw_sql) != "" do
        expanded = Engine.expand_sql(target.raw_sql, sample_vars, from_dt, to_dt, "Etc/UTC")

        assert :ok == Security.validate_read_only_sql(expanded),
               "Dashboard #{meta.uid} panel #{panel.id} failed validation: #{expanded}"
      end
    end
  end
end
