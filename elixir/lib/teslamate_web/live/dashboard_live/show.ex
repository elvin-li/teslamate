defmodule TeslaMateWeb.DashboardLive.Show do
  use TeslaMateWeb, :live_view

  alias TeslaMateWeb.Dashboards.Engine

  on_mount {TeslaMateWeb.InitAssigns, :locale}

  @impl true
  def mount(%{"uid" => uid}, %{"settings" => settings}, socket) do
    case Engine.get_dashboard(uid) do
      {:ok, dashboard} ->
        {:ok,
         assign(socket,
           settings: settings,
           uid: uid,
           dashboard: dashboard,
           all_dashboards: Engine.list_dashboards(false),
           presets: Engine.presets(),
           result: nil,
           page_title: dashboard.title
         )}

      {:error, :not_found} ->
        {:ok,
         socket
         |> put_flash(:info, "Dashboard not found")
         |> push_navigate(to: ~p"/dashboards")}
    end
  end

  @impl true
  def handle_params(params, _uri, socket) do
    range = Map.get(params, "range")
    vars = Map.drop(params, ["uid", "range"])
    result = Engine.execute_dashboard(socket.assigns.dashboard, range: range, vars: vars)
    {:noreply, assign(socket, result: result)}
  end

  @impl true
  def handle_event("set-range", %{"range" => range}, socket) do
    vars = Map.take(socket.assigns.result.vars, Enum.map(socket.assigns.result.var_controls, & &1.name) ++ ["car_id"])
    qp = Map.put(vars, "range", range)
    {:noreply, push_patch(socket, to: ~p"/dashboards/#{socket.assigns.uid}?#{qp}")}
  end

  def handle_event("update-filters", params, socket) do
    clean =
      params
      |> Map.drop(["_target"])
      |> Map.put("range", socket.assigns.result.range_key)

    {:noreply, push_patch(socket, to: ~p"/dashboards/#{socket.assigns.uid}?#{clean}")}
  end

  def handle_event("switch-dashboard", %{"uid" => target_uid}, socket) do
    {:noreply, push_navigate(socket, to: ~p"/dashboards/#{target_uid}")}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="mb-4">
      <div class="box py-3 px-4">
        <div class="is-flex is-flex-wrap-wrap is-justify-content-space-between is-align-items-center" style="gap: 0.75rem;">
          <div class="is-flex is-align-items-center is-flex-wrap-wrap" style="gap: 0.6rem;">
            <.link navigate={~p"/dashboards"} class="button is-small is-light">
              <span class="icon is-small"><i class="mdi mdi-view-dashboard"></i></span>
              <span>{gettext("Dashboards")}</span>
            </.link>

            <form phx-change="switch-dashboard">
              <div class="select is-small">
                <select name="uid">
                  <%= for d <- @all_dashboards do %>
                    <option value={d.uid} selected={d.uid == @uid}>{d.title}</option>
                  <% end %>
                </select>
              </div>
            </form>
          </div>

          <%= if @result do %>
            <div class="buttons has-addons mb-0">
              <%= for {key, label, _} <- @presets do %>
                <button
                  type="button"
                  phx-click="set-range"
                  phx-value-range={key}
                  class={["button is-small mb-0", if(@result.range_key == key, do: "is-info is-selected")]}
                >
                  {label}
                </button>
              <% end %>
            </div>
          <% end %>
        </div>

        <%= if @result && (length(@result.cars) > 1 or @result.var_controls != []) do %>
          <form phx-change="update-filters" class="is-flex is-flex-wrap-wrap is-align-items-center mt-3" style="gap: 0.6rem;">
            <%= if length(@result.cars) > 1 do %>
              <div class="field is-horizontal mb-0">
                <div class="control">
                  <div class="select is-small">
                    <select name="car_id">
                      <%= for c <- @result.cars do %>
                        <option value={c.id} selected={to_string(c.id) == @result.vars["car_id"]}>
                          {c.name || "Car ##{c.id}"}
                        </option>
                      <% end %>
                    </select>
                  </div>
                </div>
              </div>
            <% end %>

            <%= for ctrl <- @result.var_controls do %>
              <div class="is-flex is-align-items-center" style="gap: 0.3rem;">
                <span class="is-size-7 has-text-grey">{ctrl.label}:</span>
                <%= if ctrl.options != [] do %>
                  <div class="select is-small">
                    <select name={ctrl.name}>
                      <%= for {txt, val} <- ctrl.options do %>
                        <option value={val} selected={val == ctrl.value}>{txt}</option>
                      <% end %>
                    </select>
                  </div>
                <% else %>
                  <input
                    type="text"
                    name={ctrl.name}
                    value={ctrl.value}
                    class="input is-small"
                    style="width: 7rem;"
                    phx-debounce="350"
                  />
                <% end %>
              </div>
            <% end %>
          </form>
        <% end %>
      </div>

      <%= if @result do %>
        <div class="columns is-multiline">
          <%= for panel <- @dashboard.panels do %>
            <%= if panel.type == "row" do %>
              <div class="column is-12 py-1">
                <h2 class="title is-6 mb-0 mt-2">{panel.title}</h2>
              </div>
            <% else %>
              <div class={grid_col_class(panel.grid_w)}>
                <div class="box" style="height: 100%; overflow-x: auto;">
                  <%= if panel.title != "" do %>
                    <p class="heading has-text-weight-semibold mb-2">
                      {interpolate_title(panel.title, @result.vars)}
                    </p>
                  <% end %>
                  {render_panel_body(panel, Map.get(@result.panels, panel.id))}
                </div>
              </div>
            <% end %>
          <% end %>
        </div>
      <% end %>
    </div>
    """
  end

  defp grid_col_class(w) when w <= 4, do: "column is-2-desktop is-6-tablet is-6-mobile"
  defp grid_col_class(w) when w <= 6, do: "column is-3-desktop is-6-tablet is-6-mobile"
  defp grid_col_class(w) when w <= 8, do: "column is-4-desktop is-6-tablet"
  defp grid_col_class(w) when w <= 12, do: "column is-6-desktop is-12-tablet"
  defp grid_col_class(w) when w <= 16, do: "column is-8-desktop is-12-tablet"
  defp grid_col_class(_), do: "column is-12"

  defp interpolate_title(title, vars) do
    TeslaMateWeb.Dashboards.Security.interpolate_variables(title, vars)
  end

  defp render_panel_body(%{type: "text", content: content}, _) do
    assigns = %{content: content || ""}
    ~H"<div class='content is-size-7'>{@content}</div>"
  end

  defp render_panel_body(_panel, %{error: err}) when is_binary(err) do
    assigns = %{err: err}
    ~H"<p class='has-text-danger is-size-7'>{@err}</p>"
  end

  defp render_panel_body(%{type: type} = panel, %{frames: [frame | _]})
       when type in ["stat", "gauge", "bargauge"] do
    val =
      case frame.rows do
        [[single] | _] -> Engine.format_cell(single)
        [row | _] -> row |> List.last() |> Engine.format_cell()
        _ -> "—"
      end

    assigns = %{val: if(val == "", do: "—", else: val), unit: format_unit(panel.unit)}

    ~H"""
    <div class="py-2 has-text-centered">
      <span class="title is-4">{@val}</span>
      <%= if @unit != "" do %>
        <span class="is-size-7 has-text-grey ml-1">{@unit}</span>
      <% end %>
    </div>
    """
  end

  defp render_panel_body(%{type: type}, %{frames: frames})
       when type in ["timeseries", "graph", "barchart"] and frames != [] do
    points = extract_xy_points(hd(frames))

    if length(points) >= 2 do
      svg_polyline(points)
    else
      render_frames_table(frames)
    end
  end

  defp render_panel_body(_panel, %{frames: frames}) when frames != [] do
    render_frames_table(frames)
  end

  defp render_panel_body(_panel, _) do
    assigns = %{}
    ~H"<p class='has-text-grey is-size-7'>—</p>"
  end

  defp render_frames_table([frame | _]) do
    assigns = %{cols: frame.columns, rows: Enum.take(frame.rows, 200), total: length(frame.rows)}

    ~H"""
    <%= if @rows == [] do %>
      <p class="has-text-grey is-size-7">—</p>
    <% else %>
      <table class="table is-narrow is-striped is-hoverable is-fullwidth is-size-7">
        <thead>
          <tr>
            <%= for col <- @cols do %>
              <th>{col}</th>
            <% end %>
          </tr>
        </thead>
        <tbody>
          <%= for row <- @rows do %>
            <tr>
              <%= for cell <- row do %>
                <td>{Engine.format_cell(cell)}</td>
              <% end %>
            </tr>
          <% end %>
        </tbody>
      </table>
    <% end %>
    """
  end

  defp extract_xy_points(%{rows: rows}) do
    rows
    |> Enum.with_index()
    |> Enum.flat_map(fn {row, idx} ->
      case row do
        [x, y | _] ->
          with {:ok, yn} <- to_float(y) do
            xn =
              case to_epoch(x) do
                {:ok, e} -> e
                :error -> idx * 1.0
              end

            [{xn, yn}]
          else
            _ -> []
          end

        _ ->
          []
      end
    end)
  end

  defp svg_polyline(points) do
    xs = Enum.map(points, &elem(&1, 0))
    ys = Enum.map(points, &elem(&1, 1))
    min_x = Enum.min(xs)
    max_x = max(Enum.max(xs), min_x + 1.0)
    min_y = Enum.min(ys)
    max_y = max(Enum.max(ys), min_y + 0.001)

    coords =
      points
      |> Enum.take_every(max(div(length(points), 400), 1))
      |> Enum.map_join(" ", fn {x, y} ->
        px = Float.round((x - min_x) / (max_x - min_x) * 580.0 + 10.0, 1)
        py = Float.round(150.0 - (y - min_y) / (max_y - min_y) * 130.0, 1)
        "#{px},#{py}"
      end)

    assigns = %{
      coords: coords,
      min_lbl: :erlang.float_to_binary(min_y, [:compact, decimals: 1]),
      max_lbl: :erlang.float_to_binary(max_y, [:compact, decimals: 1])
    }

    ~H"""
    <div>
      <svg viewBox="0 0 600 160" style="width: 100%; height: 160px;">
        <polyline
          fill="none"
          stroke="#3273dc"
          stroke-width="2"
          stroke-linejoin="round"
          points={@coords}
        />
      </svg>
      <div class="is-flex is-justify-content-space-between is-size-7 has-text-grey">
        <span>min: {@min_lbl}</span>
        <span>max: {@max_lbl}</span>
      </div>
    </div>
    """
  end

  defp to_float(%Decimal{} = d), do: {:ok, Decimal.to_float(d)}
  defp to_float(n) when is_integer(n), do: {:ok, n * 1.0}
  defp to_float(n) when is_float(n), do: {:ok, n}
  defp to_float(_), do: :error

  defp to_epoch(%DateTime{} = dt), do: {:ok, DateTime.to_unix(dt, :millisecond) * 1.0}

  defp to_epoch(%NaiveDateTime{} = ndt) do
    {:ok, DateTime.from_naive!(ndt, "Etc/UTC") |> DateTime.to_unix(:millisecond) |> Kernel.*(1.0)}
  end

  defp to_epoch(n) when is_number(n), do: {:ok, n * 1.0}
  defp to_epoch(_), do: :error

  defp format_unit(nil), do: ""
  defp format_unit("none"), do: ""
  defp format_unit("short"), do: ""
  defp format_unit("percent"), do: "%"
  defp format_unit("kwatt"), do: "kW"
  defp format_unit("kwatth"), do: "kWh"
  defp format_unit("watt"), do: "W"
  defp format_unit("volt"), do: "V"
  defp format_unit("amp"), do: "A"
  defp format_unit("lengthkm"), do: "km"
  defp format_unit("lengthmi"), do: "mi"
  defp format_unit("velocitykmh"), do: "km/h"
  defp format_unit("velocitymph"), do: "mph"
  defp format_unit("celsius"), do: "°C"
  defp format_unit("fahrenheit"), do: "°F"
  defp format_unit("pressurebar"), do: "bar"
  defp format_unit("pressurepsi"), do: "psi"
  defp format_unit(u) when is_binary(u), do: String.replace_prefix(u, "currency", "")
end
