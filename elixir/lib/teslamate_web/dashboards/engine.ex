defmodule TeslaMateWeb.Dashboards.Engine do
  @moduledoc """
  Native embedded Grafana JSON dashboard interpreter and read-only PostgreSQL
  query executor. Allows TeslaMate to render all official `grafana/dashboards/*.json`
  views directly inside the web app without running an external Grafana container.
  """

  alias TeslaMate.{Log, Repo, Settings}
  alias TeslaMateWeb.Dashboards.Security

  @dashboards_dir Path.expand("../../../../../grafana/dashboards", __DIR__)

  @presets [
    {"6h", "6h", 6 * 3600},
    {"24h", "24h", 24 * 3600},
    {"7d", "7d", 7 * 86_400},
    {"30d", "30d", 30 * 86_400},
    {"90d", "90d", 90 * 86_400},
    {"6M", "6M", 180 * 86_400},
    {"1y", "1y", 365 * 86_400},
    {"all", "All", 10 * 365 * 86_400}
  ]

  def presets, do: @presets

  def list_dashboards(include_internal \\ false) do
    top = load_dir(@dashboards_dir, "General")

    internal =
      if include_internal do
        load_dir(Path.join(@dashboards_dir, "internal"), "Internal")
      else
        []
      end

    Enum.sort_by(top ++ internal, &{&1.folder, &1.title})
  end

  def get_dashboard(uid) when is_binary(uid) do
    list_dashboards(true)
    |> Enum.find(&(&1.uid == uid))
    |> case do
      nil -> {:error, :not_found}
      meta -> {:ok, File.read!(meta.path) |> Jason.decode!() |> normalize_dashboard(meta.folder)}
    end
  end

  def execute_dashboard(dashboard, opts \\ []) do
    settings = Settings.get_global_settings!()
    cars = Log.list_cars()
    default_car_id =
      case cars do
        [first | _] -> to_string(first.id)
        [] -> "1"
      end

    range_key = Keyword.get(opts, :range) || default_range_key(dashboard.time_from)
    {from_dt, to_dt} = resolve_time_window(range_key)
    timezone = Keyword.get(opts, :timezone) || System.get_env("TZ") || "Etc/UTC"
    user_vars = Keyword.get(opts, :vars, %{})

    base_vars = %{
      "car_id" => Map.get(user_vars, "car_id", default_car_id),
      "length_unit" => to_string(settings.unit_of_length),
      "temp_unit" => to_string(settings.unit_of_temperature),
      "pressure_unit" => to_string(settings.unit_of_pressure),
      "preferred_range" => to_string(settings.preferred_range),
      "alternative_length_unit" => if(settings.unit_of_length == :mi, do: "ft", else: "m"),
      "base_url" => settings.base_url || ""
    }

    {resolved_vars, var_controls} =
      resolve_template_vars(dashboard.templating, Map.merge(base_vars, user_vars), from_dt, to_dt, timezone)

    raw_panels_by_id = Map.new(dashboard.panels, &{&1.id, &1})

    {:ok, panel_results} =
      Repo.transaction(fn ->
        Repo.query!("SET LOCAL TRANSACTION READ ONLY")
        Repo.query!("SET LOCAL statement_timeout = '15000ms'")

        Enum.reduce(dashboard.panels, %{}, fn panel, acc ->
          cond do
            panel.type in ["row", "text"] ->
              Map.put(acc, panel.id, %{frames: [], error: nil})

            panel.shared_source_id != nil ->
              shared =
                Map.get_lazy(acc, panel.shared_source_id, fn ->
                  case Map.get(raw_panels_by_id, panel.shared_source_id) do
                    nil -> %{frames: [], error: nil}
                    src -> run_panel_targets(src, resolved_vars, from_dt, to_dt, timezone)
                  end
                end)

              Map.put(acc, panel.id, shared)

            true ->
              Map.put(acc, panel.id, run_panel_targets(panel, resolved_vars, from_dt, to_dt, timezone))
          end
        end)
      end)

    %{
      range_key: range_key,
      from_dt: from_dt,
      to_dt: to_dt,
      vars: resolved_vars,
      var_controls: var_controls,
      cars: cars,
      panels: panel_results
    }
  end

  @doc """
  Expands Grafana PostgreSQL macros and declared variables into a pure PostgreSQL SELECT statement.
  """
  def expand_sql(raw_sql, vars, %DateTime{} = from_dt, %DateTime{} = to_dt, timezone \\ "Etc/UTC") do
    from_iso = DateTime.to_iso8601(from_dt)
    to_iso = DateTime.to_iso8601(to_dt)
    from_sec = DateTime.to_unix(from_dt, :second)
    to_sec = DateTime.to_unix(to_dt, :second)
    from_ms = from_sec * 1000
    to_ms = to_sec * 1000
    span_sec = max(to_sec - from_sec, 60)
    interval_sec = max(div(span_sec, 600), 5)
    safe_tz = Security.sanitize_scalar(timezone)

    sql =
      raw_sql
      |> String.replace("$__timezone", safe_tz)
      |> String.replace("${__from:date:seconds}", Integer.to_string(from_sec))
      |> String.replace("${__to:date:seconds}", Integer.to_string(to_sec))
      |> String.replace("${__from:date:iso}", from_iso)
      |> String.replace("${__to:date:iso}", to_iso)
      |> String.replace("$__from", Integer.to_string(from_ms))
      |> String.replace("$__to", Integer.to_string(to_ms))
      |> String.replace("$__interval_ms", Integer.to_string(interval_sec * 1000))
      |> String.replace("$__interval", "#{interval_sec}s")

    sql =
      Regex.replace(~r/\$__timeFilter\(\s*([^)]+?)\s*\)/, sql, fn _, col ->
        "#{col} BETWEEN '#{from_iso}'::timestamp AND '#{to_iso}'::timestamp"
      end)

    sql =
      Regex.replace(~r/\$__unixEpochFilter\(\s*([^)]+?)\s*\)/, sql, fn _, col ->
        "#{col} >= #{from_sec} AND #{col} <= #{to_sec}"
      end)

    sql = Regex.replace(~r/\$__timeFrom\(\s*\)/, sql, "'#{from_iso}'::timestamptz")
    sql = Regex.replace(~r/\$__timeTo\(\s*\)/, sql, "'#{to_iso}'::timestamptz")
    sql = Regex.replace(~r/\$__unixEpochFrom\(\s*\)/, sql, Integer.to_string(from_sec))
    sql = Regex.replace(~r/\$__unixEpochTo\(\s*\)/, sql, Integer.to_string(to_sec))

    sql =
      Regex.replace(~r/\$__timeGroupAlias\(\s*([^,]+?)\s*,\s*'([^']+)'(?:\s*,\s*[^)]+)?\s*\)/, sql, fn _, col, iv ->
        secs = parse_interval_secs(iv, interval_sec)
        "to_timestamp(floor(extract(epoch FROM #{col}) / #{secs}) * #{secs}) AS \"time\""
      end)

    sql =
      Regex.replace(~r/\$__timeGroup\(\s*([^,]+?)\s*,\s*'([^']+)'(?:\s*,\s*[^)]+)?\s*\)/, sql, fn _, col, iv ->
        secs = parse_interval_secs(iv, interval_sec)
        "to_timestamp(floor(extract(epoch FROM #{col}) / #{secs}) * #{secs})"
      end)

    Security.interpolate_variables(sql, vars)
  end

  defp parse_interval_secs(raw, fallback) do
    case Regex.run(~r/^(\d+)\s*([smhdwMy])$/, String.trim(raw)) do
      [_, n_str, unit] ->
        n = String.to_integer(n_str)

        mult =
          case unit do
            "s" -> 1
            "m" -> 60
            "h" -> 3600
            "d" -> 86_400
            "w" -> 604_800
            "M" -> 2_592_000
            "y" -> 31_536_000
          end

        max(n * mult, 1)

      _ ->
        fallback
    end
  end

  defp run_panel_targets(panel, vars, from_dt, to_dt, timezone) do
    Enum.reduce(panel.targets, %{frames: [], error: nil}, fn target, acc ->
      if String.trim(target.raw_sql) == "" do
        acc
      else
        expanded = expand_sql(target.raw_sql, vars, from_dt, to_dt, timezone)

        case Security.validate_read_only_sql(expanded) do
          :ok ->
            case Repo.query(expanded, []) do
              {:ok, %Postgrex.Result{columns: cols, rows: rows}} ->
                frame = %{ref_id: target.ref_id, columns: cols || [], rows: rows || []}
                %{acc | frames: acc.frames ++ [frame]}

              {:error, err} ->
                %{acc | error: Exception.message(err)}
            end

          {:error, reason} ->
            %{acc | error: "Blocked unsafe SQL: #{inspect(reason)}"}
        end
      end
    end)
  end

  defp resolve_template_vars(templating, seed_vars, from_dt, to_dt, timezone) do
    Enum.reduce(templating, {seed_vars, []}, fn tv, {vars_acc, ctrls_acc} ->
      name = tv["name"]
      hide = tv["hide"] || 0
      type = tv["type"] || "custom"

      options =
        case type do
          "query" ->
            q =
              case tv["query"] do
                m when is_map(m) -> m["rawSql"] || ""
                s when is_binary(s) -> s
                _ -> ""
              end

            fetch_var_query_options(q, vars_acc, from_dt, to_dt, timezone)

          _ ->
            (tv["options"] || [])
            |> Enum.map(fn o ->
              v = to_string(o["value"] || o["text"] || "")
              t = to_string(o["text"] || v)
              {t, v}
            end)
            |> Enum.reject(fn {_, v} -> v == "$__all" end)
        end

      options =
        if tv["includeAll"] do
          all_val = to_string(tv["allValue"] || "-1")
          [{"All", all_val} | options]
        else
          options
        end

      default_val =
        Map.get_lazy(vars_acc, name, fn ->
          cur = get_in(tv, ["current", "value"])

          cond do
            is_binary(cur) and cur != "" and cur != "$__all" ->
              cur

            is_list(cur) and cur != [] ->
              hd(cur) |> to_string()

            options != [] ->
              elem(hd(options), 1)

            true ->
              ""
          end
        end)

      next_vars = Map.put(vars_acc, name, default_val)

      next_ctrls =
        if hide == 2 or name == "car_id" do
          ctrls_acc
        else
          ctrls_acc ++
            [
              %{
                name: name,
                label: tv["label"] || name,
                type: type,
                value: default_val,
                options: options
              }
            ]
        end

      {next_vars, next_ctrls}
    end)
  end

  defp fetch_var_query_options(raw_q, vars, from_dt, to_dt, timezone) do
    trimmed = String.trim(raw_q)

    if trimmed == "" do
      []
    else
      expanded = expand_sql(trimmed, vars, from_dt, to_dt, timezone)

      with :ok <- Security.validate_read_only_sql(expanded),
           {:ok, %Postgrex.Result{columns: cols, rows: rows}} <- Repo.query(expanded, []) do
        val_idx = Enum.find_index(cols, &(String.downcase(&1) == "__value")) || 0
        txt_idx = Enum.find_index(cols, &(String.downcase(&1) == "__text")) || val_idx

        Enum.map(rows, fn r ->
          v = Enum.at(r, val_idx) |> format_cell()
          t = Enum.at(r, txt_idx) |> format_cell()
          {t, v}
        end)
      else
        _ -> []
      end
    end
  end

  def format_cell(nil), do: ""
  def format_cell(%Decimal{} = d), do: Decimal.to_string(d, :normal)
  def format_cell(%DateTime{} = dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M")
  def format_cell(%NaiveDateTime{} = dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M")
  def format_cell(f) when is_float(f), do: :erlang.float_to_binary(f, [:compact, decimals: 2])
  def format_cell(v), do: to_string(v)

  defp load_dir(dir, folder) do
    if File.dir?(dir) do
      dir
      |> Path.join("*.json")
      |> Path.wildcard()
      |> Enum.flat_map(fn path ->
        case File.read(path) do
          {:ok, raw} ->
            case Jason.decode(raw) do
              {:ok, %{"uid" => uid, "title" => title} = doc} when is_binary(uid) ->
                [
                  %{
                    uid: uid,
                    title: title,
                    folder: folder,
                    path: path,
                    panel_count: length(doc["panels"] || [])
                  }
                ]

              _ ->
                []
            end

          _ ->
            []
        end
      end)
    else
      []
    end
  end

  defp normalize_dashboard(doc, folder) do
    panels =
      (doc["panels"] || [])
      |> flatten_panels()
      |> Enum.map(&normalize_panel/1)

    %{
      uid: doc["uid"],
      title: doc["title"],
      folder: folder,
      time_from: get_in(doc, ["time", "from"]) || "now-90d",
      templating: get_in(doc, ["templating", "list"]) || [],
      panels: panels
    }
  end

  defp flatten_panels(panels) do
    Enum.flat_map(panels, fn p ->
      nested = p["panels"] || []
      [Map.delete(p, "panels") | flatten_panels(nested)]
    end)
  end

  defp normalize_panel(p) do
    ds = p["datasource"]
    is_shared = ds == "-- Dashboard --" or (is_map(ds) and ds["uid"] == "-- Dashboard --")

    targets =
      (p["targets"] || [])
      |> Enum.reject(&(&1["hide"] == true))
      |> Enum.map(fn t ->
        %{
          ref_id: t["refId"] || "A",
          raw_sql: t["rawSql"] || "",
          panel_id: t["panelId"]
        }
      end)

    shared_source_id =
      if is_shared do
        Enum.find_value(targets, & &1.panel_id)
      else
        nil
      end

    gp = p["gridPos"] || %{}

    %{
      id: p["id"],
      type: p["type"] || "table",
      title: p["title"] || "",
      description: p["description"],
      unit: get_in(p, ["fieldConfig", "defaults", "unit"]),
      decimals: get_in(p, ["fieldConfig", "defaults", "decimals"]),
      grid_w: gp["w"] || 24,
      grid_h: gp["h"] || 6,
      shared_source_id: shared_source_id,
      targets: targets,
      content: get_in(p, ["options", "content"])
    }
  end

  defp default_range_key(time_from) when is_binary(time_from) do
    clean = String.replace_prefix(time_from, "now-", "")

    cond do
      Enum.any?(@presets, fn {k, _, _} -> k == clean end) -> clean
      clean == "3M" -> "90d"
      String.ends_with?(clean, "y") and clean != "1y" -> "all"
      true -> "90d"
    end
  end

  defp default_range_key(_), do: "90d"

  defp resolve_time_window(range_key) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    seconds =
      case Enum.find(@presets, fn {k, _, _} -> k == range_key end) do
        {_, _, s} -> s
        nil -> 90 * 86_400
      end

    {DateTime.add(now, -seconds, :second), now}
  end
end
