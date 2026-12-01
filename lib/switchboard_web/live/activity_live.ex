defmodule SwitchboardWeb.ActivityLive do
  @moduledoc "My activity: the person's own audit log (tool calls and web actions)."
  use SwitchboardWeb, :live_view

  import SwitchboardWeb.AuditComponents

  alias Switchboard.Audit
  alias SwitchboardWeb.AuditFeed

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, gettext("My activity"))
     |> assign(:filters, %{"kind" => "", "outcome" => ""})
     |> AuditFeed.init(:own)
     |> AuditFeed.load(:reset)}
  end

  @impl true
  def handle_info({:audit_event, event}, socket), do: {:noreply, AuditFeed.insert(socket, event)}
  def handle_info(_, socket), do: {:noreply, socket}

  @impl true
  def handle_async(:feed, result, socket), do: {:noreply, AuditFeed.loaded(socket, result)}

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} active={:activity}>
      <:crumb>{gettext("My activity")}</:crumb>
      <Layouts.page_header
        title={gettext("My activity")}
        lead={
          gettext(
            "Every tool your agents called through Switchboard, and what you changed here. Secrets are never stored."
          )
        }
      />

      <.form
        for={to_form(@filters, as: :filters)}
        id="activity-filters"
        phx-change="filter"
        class="mb-4 flex flex-wrap gap-3"
      >
        <.input
          type="select"
          name="filters[kind]"
          value={@filters["kind"]}
          options={[
            {gettext("Everything"), ""},
            {gettext("Tool calls"), "mcp"},
            {gettext("Web"), "web"}
          ]}
        />
        <.input
          type="select"
          name="filters[outcome]"
          value={@filters["outcome"]}
          options={[
            {gettext("Any outcome"), ""}
            | Enum.map(Audit.outcomes(), &{SwitchboardWeb.AuditLabels.outcome(&1), &1})
          ]}
        />
      </.form>

      <.loading_rows :if={@feed.loading && !@feed.ok?} id="audit-feed-loading" />
      <.load_error :if={@feed.failed} id="audit-feed-error" />
      <.audit_list :if={@feed.ok?} id="activity" events={@streams.events} scope={@current_scope}>
        <:empty>
          <.empty_state icon="hero-queue-list" title={gettext("Nothing here yet")}>
            {gettext(
              "Once your agent calls Switchboard, every call shows up here. Get started shows how to connect it and what to try first."
            )}
            <:actions>
              <.button id="activity-start" size="sm" variant="primary" navigate={~p"/start"}>
                {gettext("Get started")}
              </.button>
            </:actions>
          </.empty_state>
        </:empty>
      </.audit_list>

      <div :if={@more?} class="mt-4 flex justify-center">
        <.button
          id="load-more"
          phx-click="more"
          loading={!!@feed.loading}
          phx-disable-with={gettext("Loading…")}
        >{gettext("Load more")}</.button>
      </div>
    </Layouts.app>
    """
  end

  @impl true
  def handle_event("filter", %{"filters" => filters}, socket) do
    {:noreply,
     socket |> assign(:filters, Map.take(filters, ["kind", "outcome"])) |> AuditFeed.load(:reset)}
  end

  def handle_event("retry", _, socket),
    do: {:noreply, AuditFeed.load(socket, socket.assigns.load_mode)}

  def handle_event("more", _, %{assigns: %{more?: true, feed: %{loading: nil}}} = socket),
    do: {:noreply, AuditFeed.load(socket, :more)}

  def handle_event("more", _, socket), do: {:noreply, socket}
end
