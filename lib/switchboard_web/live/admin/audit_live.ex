defmodule SwitchboardWeb.Admin.AuditLive do
  @moduledoc "Admin: everyone's audit log, filterable by person, kind, action and outcome."
  use SwitchboardWeb, :live_view

  import SwitchboardWeb.AuditComponents

  alias Switchboard.Audit
  alias SwitchboardWeb.AuditFeed
  alias SwitchboardWeb.AuditLabels

  @filter_keys ~w(username kind action outcome)

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, gettext("Audit log"))
     |> AuditFeed.init(:admin)
     |> load_filters()
     |> assign(:retention, Audit.retention_days())}
  end

  defp load_filters(socket) do
    assign_async(socket, :filter_options, fn ->
      usernames = Enum.map(Switchboard.Accounts.list_users(), & &1.username)
      {:ok, %{filter_options: %{actions: Audit.actions(), usernames: usernames}}}
    end)
  end

  @impl true
  def handle_params(params, _uri, socket) do
    filters = Map.new(@filter_keys, &{&1, params[&1] || ""})
    {:noreply, socket |> assign(:filters, filters) |> AuditFeed.load(:reset)}
  end

  @impl true
  def handle_info({:audit_event, event}, socket), do: {:noreply, AuditFeed.insert(socket, event)}
  def handle_info(_, socket), do: {:noreply, socket}

  @impl true
  def handle_async(:feed, result, socket), do: {:noreply, AuditFeed.loaded(socket, result)}

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} active={:admin_audit} width="wide">
      <:crumb>{gettext("Admin")}</:crumb>
      <:crumb>{gettext("Audit log")}</:crumb>
      <Layouts.page_header
        title={gettext("Audit log")}
        lead={gettext("Append-only. Rows older than %{days} days are deleted.", days: @retention)}
      />

      <.form
        for={to_form(@filters, as: :f)}
        id="audit-filters"
        phx-change="filter"
        class="mb-4 flex flex-wrap gap-3"
      >
        <.input
          type="select"
          name="f[username]"
          value={@filters["username"]}
          options={[
            {gettext("Everyone"), ""}
            | filter_options(@filter_options, :usernames, @filters["username"])
          ]}
        />
        <.input
          type="select"
          name="f[kind]"
          value={@filters["kind"]}
          options={[
            {gettext("Everything"), ""},
            {gettext("Tool calls"), "mcp"},
            {gettext("Web"), "web"}
          ]}
        />
        <.input
          type="select"
          name="f[action]"
          value={@filters["action"]}
          options={[
            {gettext("Any action"), ""}
            | Enum.map(
                filter_options(@filter_options, :actions, @filters["action"]),
                &{AuditLabels.action(&1), &1}
              )
          ]}
        />
        <.input
          type="select"
          name="f[outcome]"
          value={@filters["outcome"]}
          options={[
            {gettext("Any outcome"), ""} | Enum.map(Audit.outcomes(), &{AuditLabels.outcome(&1), &1})
          ]}
        />
      </.form>

      <.load_error :if={@filter_options.failed} id="audit-filters-error" event="retry_filters" />
      <.loading_rows :if={@feed.loading && !@feed.ok?} id="audit-feed-loading" />
      <.load_error :if={@feed.failed} id="audit-feed-error" />
      <.audit_list
        :if={@feed.ok?}
        id="audit"
        events={@streams.events}
        scope={@current_scope}
        show_user
      />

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

  defp filter_options(state, key, selected) do
    options = if state.ok?, do: Map.fetch!(state.result, key), else: []
    if selected in [nil, ""] or selected in options, do: options, else: [selected | options]
  end

  @impl true
  def handle_event("filter", %{"f" => f}, socket) do
    query = f |> Map.take(@filter_keys) |> Map.reject(fn {_k, v} -> v == "" end)
    {:noreply, push_patch(socket, to: ~p"/admin/audit?#{query}")}
  end

  def handle_event("retry_filters", _, socket), do: {:noreply, load_filters(socket)}

  def handle_event("retry", _, socket),
    do: {:noreply, AuditFeed.load(socket, socket.assigns.load_mode)}

  def handle_event("more", _, %{assigns: %{more?: true, feed: %{loading: nil}}} = socket),
    do: {:noreply, AuditFeed.load(socket, :more)}

  def handle_event("more", _, socket), do: {:noreply, socket}
end
