defmodule TeslaMateWeb.DashboardLive.Index do
  use TeslaMateWeb, :live_view

  alias TeslaMateWeb.Dashboards.Engine

  on_mount {TeslaMateWeb.InitAssigns, :locale}

  @impl true
  def mount(_params, %{"settings" => settings}, socket) do
    dashboards = Engine.list_dashboards(false)

    {:ok,
     assign(socket,
       settings: settings,
       dashboards: dashboards,
       page_title: gettext("Dashboards")
     )}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <nav class="breadcrumb" aria-label="breadcrumbs">
      <ul>
        <li><.link navigate={~p"/"}>{gettext("Home")}</.link></li>
        <li class="is-active"><a href="#">{gettext("Dashboards")}</a></li>
      </ul>
    </nav>

    <div class="columns is-multiline">
      <%= for dash <- @dashboards do %>
        <div class="column is-4-desktop is-6-tablet">
          <.link
            navigate={~p"/dashboards/#{dash.uid}"}
            class="box is-block"
            style="height: 100%;"
          >
            <div class="is-flex is-justify-content-space-between is-align-items-center">
              <span class="has-text-weight-semibold">{dash.title}</span>
              <span class="tag is-light is-small">{dash.panel_count}</span>
            </div>
          </.link>
        </div>
      <% end %>
    </div>
    """
  end
end
