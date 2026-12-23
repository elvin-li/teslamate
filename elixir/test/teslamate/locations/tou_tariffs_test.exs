defmodule TeslaMate.LocationsTouTariffsTest do
  use ExUnit.Case, async: true

  alias TeslaMate.Locations.GeoFenceTariff

  describe "validate_schedule/1" do
    test "accepts 2-tier overnight peak/off-peak and weekday/weekend 24h schedules" do
      two_tier = [
        %{start_minute: 22 * 60, end_minute: 8 * 60, cost_per_kwh: Decimal.new("0.31"), days_mask: 127},
        %{start_minute: 8 * 60, end_minute: 22 * 60, cost_per_kwh: Decimal.new("0.62"), days_mask: 127}
      ]

      assert :ok = GeoFenceTariff.validate_schedule(two_tier)

      wk_we = [
        %{start_minute: 0, end_minute: 0, cost_per_kwh: Decimal.new("0.58"), days_mask: 31},
        %{start_minute: 0, end_minute: 0, cost_per_kwh: Decimal.new("0.32"), days_mask: 96}
      ]

      assert :ok = GeoFenceTariff.validate_schedule(wk_we)
    end

    test "rejects cross-midnight weekday overlap" do
      overlapping = [
        %{start_minute: 22 * 60, end_minute: 8 * 60, cost_per_kwh: Decimal.new("0.30"), days_mask: 1},
        %{start_minute: 6 * 60, end_minute: 12 * 60, cost_per_kwh: Decimal.new("0.60"), days_mask: 2}
      ]

      assert {:error, msg} = GeoFenceTariff.validate_schedule(overlapping)
      assert msg =~ "06:00"
    end
  end

  describe "compute_spans_cost/4" do
    test "splits charging spans across tariff boundaries and overnight windows" do
      rules = [
        %{start_minute: 22 * 60, end_minute: 8 * 60, cost_per_kwh: Decimal.new("0.30"), days_mask: 127},
        %{start_minute: 8 * 60, end_minute: 22 * 60, cost_per_kwh: Decimal.new("0.70"), days_mask: 127}
      ]

      # 07:30Z -> 08:30Z (10 kWh evenly across 08:00 boundary -> 5 * 0.30 + 5 * 0.70 = 5.00)
      spans = [{~U[2026-06-01 07:30:00Z], ~U[2026-06-01 08:30:00Z], Decimal.new("10.0")}]
      cost = GeoFenceTariff.compute_spans_cost(spans, rules, Decimal.new("0.50"), "Etc/UTC")
      assert Decimal.equal?(Decimal.round(cost, 2), Decimal.new("5.00"))
    end
  end
end
