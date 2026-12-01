defmodule SwitchboardWeb.Admin.PeopleLive do
  @moduledoc "Admin: everyone who has signed in, with their clients and tokens, and revoke-all."
  use SwitchboardWeb, :live_view

  import Ecto.Query, only: [from: 2]

  alias Phoenix.LiveView.AsyncResult
  alias Switchboard.{Accounts, Audit, OAuth, Watches}
  alias Switchboard.Accounts
  alias Switchboard.Accounts.User
  alias Switchboard.OAuth.Grant
  alias Switchboard.PersonalTokens.PersonalToken
  alias Switchboard.Repo
  alias SwitchboardWeb.UserAuth

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Audit.subscribe_admin()
      Watches.subscribe_admin()
      OAuth.subscribe_grants_admin()
    end

    {:ok,
     socket
     |> assign(page_title: gettext("People"), feed: AsyncResult.loading())
     |> stream_configure(:people, dom_id: &"user-#{&1.user.id}")
     |> stream(:people, [])
     |> load()}
  end

  defp load(socket) do
    start_async(socket, :people, fn ->
      counts = counts()

      for user <- Accounts.list_users() do
        %{
          user: user,
          grants: Map.get(counts.grants, user.id, 0),
          tokens: Map.get(counts.tokens, user.id, 0),
          watches: Map.get(counts.watches, user.id, 0)
        }
      end
    end)
  end

  @impl true
  def handle_async(:people, {:ok, rows}, socket),
    do:
      {:noreply,
       socket |> update(:feed, &AsyncResult.ok(&1, true)) |> stream(:people, rows, reset: true)}

  def handle_async(:people, {:exit, _}, socket),
    do: {:noreply, update(socket, :feed, &AsyncResult.failed(&1, :unavailable))}

  @impl true
  def handle_info(event, socket) when event in [:watches_changed, :grants_changed],
    do: {:noreply, load(socket)}

  def handle_info({:audit_event, %{action: action}}, socket)
      when action in ~w(login oauth.token_issued client.revoked client.removed_stale personal_token.created personal_token.revoked admin.revoke_all),
      do: {:noreply, load(socket)}

  def handle_info(_, socket), do: {:noreply, socket}

  # Active grants and personal tokens per person, in two queries.
  defp counts do
    grants =
      from(g in Grant,
        where: is_nil(g.revoked_at),
        group_by: g.user_id,
        select: {g.user_id, count()}
      )
      |> Repo.all()
      |> Map.new()

    tokens =
      from(t in PersonalToken,
        where: is_nil(t.revoked_at),
        group_by: t.user_id,
        select: {t.user_id, count()}
      )
      |> Repo.all()
      |> Map.new()

    %{grants: grants, tokens: tokens, watches: Watches.active_counts()}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} active={:admin_people}>
      <:crumb>{gettext("Admin")}</:crumb>
      <:crumb>{gettext("People")}</:crumb>
      <Layouts.page_header
        title={gettext("People")}
        lead={gettext("Manage access and see each person’s active connections and watches.")}
      />

      <.loading_rows :if={@feed.loading} id="people-loading" count={5} />
      <.load_error :if={@feed.failed} id="people-error" />
      <.table :if={@feed.ok?} id="people" rows={@streams.people} row_item={&elem(&1, 1)}>
        <:col :let={%{user: user}} label={gettext("Person")}>
          <div class="flex items-center gap-2.5">
            <.avatar name={User.display_name(user)} color={User.avatar_color(user)} size="sm" />
            <div class="min-w-0">
              <div class="truncate font-medium text-fg">
                {User.display_name(user)}
                <.badge :if={user.admin} tone="accent" class="ml-1">{gettext("admin")}</.badge>
              </div>
              <div class="truncate text-xs text-fg-subtle">@{user.username} · {user.email}</div>
            </div>
          </div>
        </:col>
        <:col :let={%{grants: grants}} label={gettext("Clients")} numeric>
          {grants}
        </:col>
        <:col :let={%{tokens: tokens}} label={gettext("Tokens")} numeric>
          {tokens}
        </:col>
        <:col :let={%{watches: watches}} label={gettext("Active watches")} numeric>
          {watches}
        </:col>
        <:col :let={%{user: user}} label={gettext("Last sign-in")}>
          <.relative_time at={user.last_login_at} scope={@current_scope} />
        </:col>
        <:action :let={%{user: user}}>
          <.button
            id={"revoke-all-#{user.id}"}
            size="sm"
            variant="danger"
            phx-click="revoke_all"
            phx-value-id={user.id}
            phx-disable-with={gettext("Revoking…")}
            data-confirm={
              gettext("Disconnect %{name}’s clients, revoke personal tokens and sign them out?",
                name: user.username
              )
            }
          >
            {gettext("Revoke all")}
          </.button>
        </:action>
      </.table>
    </Layouts.app>
    """
  end

  @impl true
  def handle_event("retry", _, socket),
    do: {:noreply, socket |> update(:feed, &AsyncResult.loading/1) |> load()}

  def handle_event("revoke_all", %{"id" => id}, socket) do
    user = Accounts.get_user!(id)
    :ok = Accounts.revoke_all(socket.assigns.current_scope, user)
    UserAuth.disconnect_sessions(user)

    {:noreply,
     socket
     |> put_flash(:info, gettext("Revoked everything for %{name}.", name: user.username))
     |> load()}
  end
end
