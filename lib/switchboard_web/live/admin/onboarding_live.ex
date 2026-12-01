defmodule SwitchboardWeb.Admin.OnboardingLive do
  @moduledoc """
  Admin: how far each person got on Get started (agent connected, accounts linked, prompts
  tried) and when they were last active, to spot who is stuck without asking. Read-only; the
  data is `Switchboard.Onboarding.overview/0`.
  """
  use SwitchboardWeb, :live_view

  alias Switchboard.Accounts.User
  alias Phoenix.LiveView.AsyncResult
  alias Switchboard.{Audit, Onboarding}
  alias SwitchboardWeb.LiveRefresh

  @refresh_delay 500
  @activity_window 300

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Audit.subscribe_admin()

    {:ok,
     socket
     |> assign(
       page_title: gettext("Pilot progress"),
       feed: AsyncResult.loading(),
       checking_expiry?: false
     )
     |> stream_configure(:people, dom_id: &"onboarding-#{&1.user.id}")
     |> stream(:people, [])
     |> load()}
  end

  defp load(socket) do
    socket
    |> update(:feed, &AsyncResult.loading/1)
    |> start_async(:progress, fn ->
      now = DateTime.utc_now()
      rows = Enum.map(Onboarding.overview(), &Map.put(&1, :recent?, recent?(&1, now)))
      {rows, Enum.count(rows, & &1.recent?)}
    end)
  end

  defp recent?(row, now) do
    case last_active(row) do
      %DateTime{} = at -> DateTime.diff(now, at) < @activity_window
      nil -> false
    end
  end

  @impl true
  def handle_async(:progress, {:ok, {rows, active}}, socket) do
    socket =
      socket
      |> assign(feed: AsyncResult.ok(socket.assigns.feed, true), active: active)
      |> stream(:people, rows, reset: true)

    if active > 0 and not socket.assigns.checking_expiry? do
      Process.send_after(self(), :age_activity, :timer.seconds(30))
      {:noreply, assign(socket, :checking_expiry?, true)}
    else
      {:noreply, socket}
    end
  end

  def handle_async(:progress, {:exit, _}, socket),
    do: {:noreply, update(socket, :feed, &AsyncResult.failed(&1, :unavailable))}

  @impl true
  def handle_info({:audit_event, %{user_id: id}}, socket) when is_binary(id),
    do: {:noreply, LiveRefresh.schedule(socket, :refresh_progress, @refresh_delay)}

  def handle_info(:age_activity, socket),
    do:
      {:noreply,
       socket
       |> assign(:checking_expiry?, false)
       |> LiveRefresh.schedule(:refresh_progress, @refresh_delay)}

  def handle_info(:refresh_progress, socket) do
    socket = LiveRefresh.clear(socket)

    {:noreply,
     if(socket.assigns.feed.loading,
       do: LiveRefresh.schedule(socket, :refresh_progress, @refresh_delay),
       else: load(socket)
     )}
  end

  def handle_info(_, socket), do: {:noreply, socket}

  @impl true
  def handle_event("retry", _, socket), do: {:noreply, load(socket)}

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} active={:admin_onboarding}>
      <:crumb>{gettext("Admin")}</:crumb>
      <:crumb>{gettext("Pilot progress")}</:crumb>
      <Layouts.page_header
        title={gettext("Pilot progress")}
        lead={gettext("See who has connected an agent, linked accounts and tried prompts.")}
      >
        <:actions>
          <p
            :if={@feed.ok?}
            id="pilot-active-count"
            aria-live="polite"
            class="text-sm text-fg-muted tabular-nums"
          >
            {gettext("%{count} active in the last 5 minutes", count: @active)}
          </p>
        </:actions>
      </Layouts.page_header>

      <.loading_rows :if={@feed.loading && !@feed.ok?} id="onboarding-loading" count={5} />
      <.load_error :if={@feed.failed} id="onboarding-error" />
      <.table :if={@feed.ok?} id="onboarding" rows={@streams.people} row_item={&elem(&1, 1)}>
        <:col :let={row} label={gettext("Person")}>
          <div class="flex items-center gap-2.5">
            <.avatar
              name={User.display_name(row.user)}
              color={User.avatar_color(row.user)}
              size="sm"
            />
            <div class="min-w-0">
              <div class="truncate font-medium text-fg">{User.display_name(row.user)}</div>
              <div class="truncate text-xs text-fg-subtle">@{row.user.username}</div>
            </div>
          </div>
        </:col>
        <:col :let={row} label={gettext("Agent")}>
          <%= if row.agent do %>
            <div class="flex flex-col">
              <span class="flex items-center gap-1.5">
                <.icon
                  name={
                    if(row.activated, do: "hero-check-circle-mini", else: "hero-minus-circle-mini")
                  }
                  class={["size-4", if(row.activated, do: "text-success-fg", else: "text-warning-fg")]}
                />
                <span class="text-fg">{row.agent.client || gettext("Unnamed client")}</span>
              </span>
              <.relative_time at={row.agent.at} scope={@current_scope} class="text-xs text-fg-subtle" />
            </div>
          <% else %>
            <.badge tone="warning">{gettext("Not connected")}</.badge>
          <% end %>
        </:col>
        <:col :let={row} label={gettext("Accounts")}>
          <span class={[
            "tabular-nums",
            if(row.accounts_linked == row.accounts_total, do: "text-success-fg", else: "text-fg")
          ]}>
            {row.accounts_linked}/{row.accounts_total}
          </span>
          <.badge :for={system <- row.optional_linked} id={"optional-#{row.user.id}-#{system}"}>
            {optional_label(system)}
          </.badge>
        </:col>
        <:col :let={row} label={gettext("Prompts tried")}>
          <div class="flex w-28 items-center gap-2">
            <.progress
              value={row.prompts_tried}
              max={row.prompts_total}
              tone={if(row.prompts_tried >= 3, do: "success", else: "accent")}
              label={gettext("Prompts tried")}
            />
            <span class="text-xs text-fg-muted tabular-nums">
              {row.prompts_tried}/{row.prompts_total}
            </span>
          </div>
        </:col>
        <:col :let={row} label={gettext("Last active")}>
          <div class="flex items-center gap-2">
            <.badge :if={row.recent?} tone="success" dot>{gettext("Active")}</.badge>
            <.relative_time at={last_active(row)} scope={@current_scope} />
          </div>
        </:col>
        <:empty>
          <.empty_state icon="hero-users" title={gettext("Nobody has signed in yet")} />
        </:empty>
      </.table>
    </Layouts.app>
    """
  end

  # The latest of the last audit row and the last sign-in.
  defp optional_label(system) do
    case Switchboard.Upstreams.fetch(system) do
      {:ok, mod} -> mod.label()
      :error -> system
    end
  end

  defp last_active(%{last_active: a, user: %{last_login_at: b}}) do
    [a, b]
    |> Enum.reject(&is_nil/1)
    |> Enum.max(DateTime, fn -> nil end)
  end
end
