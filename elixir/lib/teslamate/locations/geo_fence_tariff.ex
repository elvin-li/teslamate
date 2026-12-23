defmodule TeslaMate.Locations.GeoFenceTariff do
  use Ecto.Schema
  import Ecto.Changeset

  alias TeslaMate.Locations.GeoFence

  schema "geofence_tariffs" do
    belongs_to :geofence, GeoFence

    field :label, :string, default: ""
    field :start_minute, :integer
    field :end_minute, :integer
    field :cost_per_kwh, :decimal
    field :days_mask, :integer, default: 127

    timestamps()
  end

  def changeset(tariff, attrs) do
    tariff
    |> cast(attrs, [:geofence_id, :label, :start_minute, :end_minute, :cost_per_kwh, :days_mask])
    |> update_change(:label, &String.trim/1)
    |> normalize_end_minute()
    |> validate_required([:start_minute, :end_minute, :cost_per_kwh, :days_mask])
    |> validate_number(:start_minute, greater_than_or_equal_to: 0, less_than: 1440)
    |> validate_number(:end_minute, greater_than_or_equal_to: 0, less_than: 1440)
    |> validate_number(:cost_per_kwh, greater_than_or_equal_to: 0)
    |> validate_number(:days_mask, greater_than: 0, less_than_or_equal_to: 127)
    |> validate_non_zero_window()
  end

  defp normalize_end_minute(changeset) do
    case get_change(changeset, :end_minute) do
      1440 -> put_change(changeset, :end_minute, 0)
      _ -> changeset
    end
  end

  defp validate_non_zero_window(changeset) do
    s = get_field(changeset, :start_minute)
    e = get_field(changeset, :end_minute)

    if is_integer(s) and is_integer(e) and s == e and s != 0 do
      add_error(changeset, :end_minute, "must differ from start_minute unless 00:00-00:00 (24h)")
    else
      changeset
    end
  end

  @doc """
  Validates that no two Time-of-Use tariff windows overlap on the same weekday and minute.
  Monday = bit 0 (`1`), ..., Sunday = bit 6 (`64`).
  """
  def validate_schedule(rules) when is_list(rules) do
    Enum.reduce_while(Enum.with_index(rules, 1), MapSet.new(), fn {rule, idx}, covered ->
      s = Map.fetch!(rule, :start_minute)
      e = case Map.fetch!(rule, :end_minute) do
        1440 -> 0
        other -> other
      end
      mask = Map.get(rule, :days_mask, 127)

      slots =
        for wd <- 0..6,
            Bitwise.band(mask, Bitwise.bsl(1, wd)) != 0,
            {d, from_m, to_m} <- expand_segments(wd, s, e),
            m <- from_m..(to_m - 1)//1 do
          d * 1440 + m
        end

      case Enum.find(slots, &MapSet.member?(covered, &1)) do
        nil ->
          {:cont, Enum.into(slots, covered)}

        slot ->
          minute_of_day = rem(slot, 1440)
          hh = div(minute_of_day, 60) |> Integer.to_string() |> String.pad_leading(2, "0")
          mm = rem(minute_of_day, 60) |> Integer.to_string() |> String.pad_leading(2, "0")
          {:halt, {:error, "Time-of-Use rule ##{idx} overlaps an earlier rule at #{hh}:#{mm}"}}
      end
    end)
    |> case do
      {:error, _} = err -> err
      _covered -> :ok
    end
  end

  defp expand_segments(wd, 0, 0), do: [{wd, 0, 1440}]
  defp expand_segments(wd, s, e) when s < e, do: [{wd, s, e}]
  defp expand_segments(wd, s, 0), do: [{wd, s, 1440}]
  defp expand_segments(wd, s, e), do: [{wd, s, 1440}, {rem(wd + 1, 7), 0, e}]

  @doc """
  Computes total energy cost across `[{utc_start, utc_end, kwh}]` spans by splitting
  each interval at local tariff boundaries and midnight/DST transitions in `timezone`.
  """
  def compute_spans_cost(spans, rules, fallback_rate, timezone \\ "Etc/UTC") do
    fb = to_dec(fallback_rate)

    Enum.reduce(spans, Decimal.new(0), fn {t0, t1, kwh}, acc ->
      kwh_dec = to_dec(kwh)

      if Decimal.compare(kwh_dec, 0) != :gt do
        acc
      else
        total_sec = max(DateTime.diff(t1, t0, :second), 0)

        if total_sec == 0 do
          rate = rate_at(t0, rules, fb, timezone)
          Decimal.add(acc, Decimal.mult(kwh_dec, rate))
        else
          cuts = build_cuts(t0, t1, rules, timezone)

          span_cost =
            cuts
            |> Enum.chunk_every(2, 1, :discard)
            |> Enum.reduce(Decimal.new(0), fn [a, b], sub_acc ->
              sub_sec = DateTime.diff(b, a, :second)

              if sub_sec <= 0 do
                sub_acc
              else
                frac = Decimal.div(Decimal.new(sub_sec), Decimal.new(total_sec))
                rate = rate_at(a, rules, fb, timezone)
                Decimal.add(sub_acc, kwh_dec |> Decimal.mult(frac) |> Decimal.mult(rate))
              end
            end)

          Decimal.add(acc, span_cost)
        end
      end
    end)
  end

  defp build_cuts(t0, t1, rules, timezone) do
    mins =
      [0 | Enum.flat_map(rules, &[&1.start_minute, &1.end_minute])]
      |> Enum.filter(&(&1 >= 0 and &1 < 1440))
      |> Enum.uniq()
      |> Enum.sort()

    local_start = shift_tz(t0, timezone) |> DateTime.to_date()
    local_end = shift_tz(t1, timezone) |> DateTime.to_date()

    candidates =
      for day <- Date.range(local_start, local_end),
          m <- mins,
          {:ok, t} = Time.new(div(m, 60), rem(m, 60), 0),
          {:ok, local_dt} <- resolve_local_dt(day, t, timezone),
          {:ok, utc_dt} <- DateTime.shift_zone(local_dt, "Etc/UTC"),
          DateTime.compare(utc_dt, t0) == :gt and DateTime.compare(utc_dt, t1) == :lt do
        utc_dt
      end

    ([t0, t1] ++ candidates)
    |> Enum.uniq_by(&DateTime.to_unix(&1, :microsecond))
    |> Enum.sort(DateTime)
  end

  defp resolve_local_dt(day, time, timezone) do
    case DateTime.new(day, time, timezone) do
      {:ok, dt} -> {:ok, dt}
      {:ambiguous, first, _second} -> {:ok, first}
      {:gap, _just_before, just_after} -> {:ok, just_after}
      other -> other
    end
  end

  defp rate_at(utc_dt, rules, fallback, timezone) do
    local = shift_tz(utc_dt, timezone)
    wd = Date.day_of_week(DateTime.to_date(local)) - 1
    minute = local.hour * 60 + local.minute

    case Enum.find(rules, &rule_matches?(wd, minute, &1)) do
      nil -> fallback
      rule -> to_dec(rule.cost_per_kwh)
    end
  end

  defp rule_matches?(wd, m, %{start_minute: s, end_minute: e, days_mask: mask}) do
    cond do
      s == e ->
        Bitwise.band(mask, Bitwise.bsl(1, wd)) != 0

      s < e ->
        Bitwise.band(mask, Bitwise.bsl(1, wd)) != 0 and m >= s and m < e

      m >= s ->
        Bitwise.band(mask, Bitwise.bsl(1, wd)) != 0

      m < e ->
        prev_wd = rem(wd + 6, 7)
        Bitwise.band(mask, Bitwise.bsl(1, prev_wd)) != 0

      true ->
        false
    end
  end

  defp shift_tz(%DateTime{} = dt, timezone) do
    case DateTime.shift_zone(dt, timezone) do
      {:ok, shifted} -> shifted
      _ -> dt
    end
  end

  defp to_dec(nil), do: Decimal.new(0)
  defp to_dec(%Decimal{} = d), do: d
  defp to_dec(n) when is_integer(n), do: Decimal.new(n)
  defp to_dec(n) when is_float(n), do: Decimal.from_float(n)
  defp to_dec(s) when is_binary(s), do: Decimal.new(s)
end
