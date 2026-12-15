defmodule SwitchboardWeb.ConnectionsLive do
  @moduledoc """
  The person's upstream credentials: link a key (tested before it is stored), test it again,
  replace or remove it. GitHub is connected through its OAuth flow instead (a Connect button to
  `/auth/github`) and disconnecting revokes the grant. With a Plane token broker configured, Plane
  gets a Connect button too: after a confirmation, Switchboard asks the broker for a Plane token in
  the person's name (`Connections.connect_plane/1`). Secrets never reach the socket: the page
  only sees status and identity.
  """
  use SwitchboardWeb, :live_view

  alias Switchboard.{Connections, Plane, Upstreams}
  alias Switchboard.Connections.OAuthClient
  alias SwitchboardWeb.LiveWrite

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Connections.subscribe(socket.assigns.current_scope.user.id)

    {:ok,
     socket
     |> assign(:page_title, gettext("Connections"))
     |> assign(:linking, nil)
     |> assign(:broker, nil)
     |> assign(:link_error, nil)
     |> assign(:link_pending, false)
     |> assign(:plane_check, nil)
     |> assign(:link_attempt, 0)
     |> assign(:linked_system, nil)
     |> assign(:testing, %{})
     |> load()}
  end

  @impl true
  def handle_params(%{"token" => system}, _uri, socket) when is_binary(system),
    do: {:noreply, open_link(socket, system)}

  def handle_params(_, _uri, socket), do: {:noreply, socket}

  defp load(socket) do
    scope = socket.assigns.current_scope
    assign_async(socket, :connections, fn -> {:ok, %{connections: Connections.list(scope)}} end)
  end

  @impl true
  def handle_info({:connection_changed, system}, socket) do
    previous = socket.assigns.connections.result

    socket =
      if previous && previous[system] == nil,
        do: assign(socket, :linked_system, system),
        else: socket

    {:noreply, load(socket)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} active={:connections}>
      <:crumb>{gettext("Connections")}</:crumb>

      <Layouts.page_header
        title={gettext("Connections")}
        lead={
          gettext(
            "Switchboard calls each system as you, with your own keys, stored encrypted on the server. Your agent never sees them."
          )
        }
      />

      <.load_error :if={@connections.ok? && @connections.failed} id="connections-refresh-error" />
      <.async_result :let={connections} assign={@connections}>
        <:loading><.loading_rows id="connections-loading" count={5} /></:loading>
        <:failed><.load_error id="connections-error" /></:failed>
        <div
          :if={Enum.all?(Map.keys(connections), &(&1 == "forgejo"))}
          id="connections-start"
          class="mb-4 flex flex-wrap items-center gap-3 rounded-lg border border-border bg-surface px-4 py-3 text-sm text-fg shadow-xs"
        >
          <.icon name="hero-rocket-launch" class="size-4.5 shrink-0 text-fg-subtle" />
          <p class="min-w-0 flex-1">
            {gettext(
              "Nothing linked yet. Get started shows what each system unlocks and where to create its key."
            )}
          </p>
          <.button id="connections-start-link" size="sm" navigate={~p"/start"}>
            {gettext("Get started")}
          </.button>
        </div>

        <div id="connections" class="grid gap-3">
          <.system_card
            :for={mod <- Upstreams.all()}
            mod={mod}
            connection={connections[mod.system()]}
            just_linked={@linked_system == mod.system()}
            testing={@testing[mod.system()]}
            scope={@current_scope}
          />
        </div>
      </.async_result>

      <.dialog
        :if={@broker}
        id="broker-dialog"
        show
        title={gettext("Connect Plane")}
        on_close={JS.push("cancel_broker")}
      >
        <div class="space-y-4">
          <p id="broker-explainer" class="text-sm text-fg-muted">
            {gettext(
              "Switchboard will create a Plane API token in your name (%{email}), labelled “Switchboard” and valid for %{days} days. It acts as you, with your own workspace role. You can see and delete it in Plane under Profile settings → API tokens.",
              email: @current_scope.user.email,
              days: Switchboard.Plane.Broker.expires_in_days()
            )}
          </p>
          <p
            :if={match?({:error, _}, @broker)}
            id="broker-error"
            role="alert"
            class="text-sm text-danger-fg"
          >
            {broker_error(elem(@broker, 1))}
          </p>
          <div class="flex flex-wrap items-center justify-end gap-2 pt-2">
            <.button
              id="broker-use-token"
              variant="ghost"
              disabled={@broker == :pending}
              phx-click="broker_use_token"
            >
              {gettext("Paste a token instead")}
            </.button>
            <.button phx-click={close_dialog("broker-dialog")} disabled={@broker == :pending}>
              {gettext("Cancel")}
            </.button>
            <.button
              id="broker-confirm"
              variant="primary"
              loading={@broker == :pending}
              disabled={@broker == :pending}
              phx-click="broker_connect"
            >
              {if(@broker == :pending,
                do: gettext("Connecting…"),
                else: gettext("Create token and connect")
              )}
            </.button>
          </div>
        </div>
      </.dialog>

      <.dialog
        :if={@linking}
        id="link-dialog"
        show
        title={gettext("Link %{system}", system: @linking.label())}
        on_close={JS.push("cancel_link")}
      >
        <.form for={@form} id="link-form" phx-submit="link" class="space-y-4">
          <%= if @linking.system() == "plane" do %>
            <ol id="plane-token-steps" class="list-decimal space-y-1 pl-5 text-sm text-fg-muted">
              <li>
                <.link
                  href={@linking.key_url()}
                  id="key-url"
                  target="_blank"
                  rel="noopener noreferrer"
                  class="font-medium text-accent-fg hover:underline"
                >
                  {gettext("Create a personal token in Plane")}
                </.link>
              </li>
              <li>
                {gettext("Paste it below to check your account and access to %{workspace}.",
                  workspace: Plane.workspace()
                )}
              </li>
            </ol>
          <% else %>
            <p class="text-sm text-fg-muted">{@linking.permissions()}</p>
            <.link
              :if={@linking.key_url()}
              href={@linking.key_url()}
              target="_blank"
              rel="noopener noreferrer"
              class="inline-flex items-center gap-1 text-sm font-medium text-accent-fg hover:underline"
              id="key-url"
            >
              {gettext("Create a key in %{system}", system: @linking.label())}
              <.icon name="hero-arrow-top-right-on-square-micro" class="size-3.5" />
            </.link>
          <% end %>
          <.input
            :for={field <- @linking.fields()}
            id={"link-field-#{field.name}-#{@link_attempt}"}
            disabled={@link_pending}
            field={@form[field.name]}
            type={if(field.secret?, do: "password", else: "text")}
            label={field.label}
            autocomplete="off"
            spellcheck="false"
            phx-change={if(@linking.system() == "plane", do: "check_plane")}
            phx-debounce={if(@linking.system() == "plane", do: "400")}
          />
          <p
            :if={@plane_check}
            id="plane-token-check"
            role="status"
            class={[
              "text-sm",
              if(match?({:error, _}, @plane_check), do: "text-danger-fg", else: "text-fg-muted")
            ]}
          >
            {plane_check_message(@plane_check)}
          </p>
          <p :if={@link_error} id="link-error" role="alert" class="text-sm text-danger-fg">
            {@link_error}
          </p>
          <div class="flex justify-end gap-2 pt-2">
            <.button phx-click={close_dialog("link-dialog")}>{gettext("Cancel")}</.button>
            <.button
              type="submit"
              variant="primary"
              id="link-submit"
              loading={@link_pending}
              disabled={@link_pending || @plane_check == :checking}
              phx-disable-with={gettext("Checking…")}
            >
              {if(@link_pending, do: gettext("Checking…"), else: gettext("Test and save"))}
            </.button>
          </div>
        </.form>
      </.dialog>
    </Layouts.app>
    """
  end

  attr :mod, :atom, required: true
  attr :connection, :any, required: true
  attr :testing, :any, required: true
  attr :just_linked, :boolean, required: true
  attr :scope, :any, required: true

  defp system_card(assigns) do
    system = assigns.mod.system()
    oauth_path = OAuthClient.connect_path(system)
    connection = assigns.connection
    token_link? = assigns.mod.fields() != []
    expiring? = Connections.reconnect_soon?(connection || %{})
    needs_reconnect? = match?(%{status: "needs_reconnect"}, connection) or expiring?

    connect_path =
      oauth_path ||
        if(function_exported?(assigns.mod, :connect_path, 0), do: assigns.mod.connect_path())

    # Plane's one-button connect opens a confirmation in the page instead of following a link.
    connect_event =
      if system == "plane" and is_nil(connect_path) and Connections.plane_broker?(),
        do: "start_broker"

    can_connect? = !!(connect_path || connect_event)

    assigns =
      assign(assigns,
        system: system,
        oauth_path: oauth_path,
        connect_path: connect_path,
        token_link?: token_link?,
        connect_event: connect_event,
        expiring?: expiring?,
        needs_reconnect?: needs_reconnect?,
        managed?: connection && connection.kind in ["oauth", "broker"],
        oauth_in_menu?: connection && can_connect? && !needs_reconnect?,
        token_in_menu?:
          token_link? &&
            if(connection,
              do: !needs_reconnect? || can_connect?,
              else: !!(oauth_path || connect_event)
            ),
        disconnect?: connection && system != "forgejo",
        owner: connection && identity_label(connection.identity)
      )

    ~H"""
    <section
      id={"connection-#{@system}"}
      class={[
        "grid scroll-mt-20 gap-3 rounded-xl border border-border bg-surface p-4 shadow-xs sm:grid-cols-[minmax(0,1fr)_auto] sm:items-center",
        "transition-shadow duration-(--duration-base) target:border-accent target:ring-2 target:ring-accent/25"
      ]}
    >
      <div class="flex min-w-0 items-start gap-3">
        <div class="flex size-9 shrink-0 items-center justify-center rounded-lg bg-inset text-fg-muted">
          <.icon name={system_icon(@system)} class="size-4.5" />
        </div>
        <div class="min-w-0">
          <div class="flex flex-wrap items-center gap-2">
            <h2 class="text-md font-semibold text-fg">{@mod.label()}</h2>
            <div aria-live="polite" class="flex items-center gap-1.5">
              <.status_badge connection={@connection} expiring={@expiring?} />
              <.badge :if={@oauth_path && @connection && @connection.kind == "oauth"}>OAuth</.badge>
              <span
                :if={@just_linked && @connection && @connection.status == "ok"}
                id={"linked-cue-#{@system}"}
                class="ui-link-success inline-flex text-success-fg"
              >
                <.icon name="hero-check-circle-mini" class="size-4" />
                <span class="sr-only">{gettext("Connection ready")}</span>
              </span>
            </div>
          </div>
          <p id={"connection-owner-#{@system}"} class="mt-0.5 text-sm wrap-anywhere text-fg-muted">
            <%= cond do %>
              <% @owner -> %>
                {gettext("Belongs to %{who}", who: @owner)}
              <% @connection -> %>
                {gettext("Linked")}
              <% @oauth_path && @token_link? -> %>
                {gettext("Connect your account to use %{system} as yourself.", system: @mod.label())}
              <% true -> %>
                {@mod.permissions()}
            <% end %>
            <span :if={@connection && @connection.last_tested_at} class="text-fg-subtle">
              · {gettext("tested")} <.relative_time at={@connection.last_tested_at} scope={@scope} />
            </span>
          </p>
          <p
            :if={@connection && @connection.identity_matches == false}
            id={"mismatch-#{@system}"}
            class="mt-1.5 flex items-center gap-1.5 text-sm text-warning-fg"
          >
            <.icon name="hero-exclamation-triangle-mini" class="size-4" />
            {gettext("This key belongs to someone else, not to %{you}. Link your own key.",
              you: @scope.user.email || @scope.user.username
            )}
          </p>
          <p :if={@system == "github" && @connection} class="mt-1.5 text-sm text-fg-muted">
            {gettext("Repositories of an organization missing?")}
            <.link
              id="github-org-access"
              href={Switchboard.GitHub.app_settings_url()}
              target="_blank"
              rel="noopener noreferrer"
              class="font-medium text-accent-fg hover:underline"
            >
              {gettext("Request the organization's approval in GitHub")}
              <.icon name="hero-arrow-top-right-on-square-micro" class="size-3.5 align-text-bottom" />
            </.link>
          </p>
        </div>
      </div>

      <div class="grid grid-cols-[8rem_1.75rem] items-center justify-self-end gap-2">
        <div id={"primary-#{@system}"} class="flex justify-end">
          <%= cond do %>
            <% @connection && !@needs_reconnect? -> %>
              <.button
                id={"test-#{@system}"}
                size="sm"
                icon="hero-bolt-mini"
                loading={@testing == :test}
                disabled={!!@testing}
                phx-disable-with={gettext("Checking…")}
                phx-click="test"
                phx-value-system={@system}
              >
                {gettext("Test")}
              </.button>
            <% @connect_path || @system == "forgejo" -> %>
              <.button
                id={if(@needs_reconnect?, do: "reconnect-#{@system}", else: "connect-#{@system}")}
                size="sm"
                variant="primary"
                href={@connect_path || ~p"/auth/forgejo"}
              >
                {if(@needs_reconnect?, do: gettext("Reconnect"), else: gettext("Connect"))}
              </.button>
            <% @connect_event -> %>
              <.button
                id={if(@needs_reconnect?, do: "reconnect-#{@system}", else: "connect-#{@system}")}
                size="sm"
                variant="primary"
                disabled={!!@testing}
                phx-click={@connect_event}
              >
                {if(@needs_reconnect?, do: gettext("Reconnect"), else: gettext("Connect"))}
              </.button>
            <% @token_link? -> %>
              <.button
                id={"link-#{@system}"}
                size="sm"
                variant="primary"
                disabled={!!@testing}
                phx-click="start_link"
                phx-value-system={@system}
              >
                {if(@needs_reconnect?, do: gettext("Reconnect"), else: gettext("Connect"))}
              </.button>
          <% end %>
        </div>
        <.dropdown
          :if={@oauth_in_menu? || @token_in_menu? || @disconnect?}
          id={"actions-#{@system}"}
          label={gettext("%{system} actions", system: @mod.label())}
          disabled={!!@testing}
        >
          <:item
            :if={@oauth_in_menu? && @connect_path}
            id={if(@managed?, do: "reconnect-#{@system}", else: "connect-#{@system}")}
            icon="hero-arrow-path-mini"
            href={@connect_path}
          >
            {if(@managed?, do: gettext("Reconnect"), else: gettext("Use OAuth instead"))}
          </:item>
          <:item
            :if={@oauth_in_menu? && @connect_event}
            id={if(@managed?, do: "reconnect-#{@system}", else: "connect-#{@system}")}
            icon="hero-arrow-path-mini"
            phx-click={@connect_event}
          >
            {if(@managed?, do: gettext("Reconnect"), else: gettext("Connect automatically"))}
          </:item>
          <:item
            :if={@token_in_menu?}
            id={if(@connection, do: "replace-#{@system}", else: "link-#{@system}")}
            icon="hero-key-mini"
            phx-click="start_link"
            phx-value-system={@system}
          >
            {if(!@connection || @managed?,
              do: gettext("Use a token instead"),
              else: gettext("Replace token")
            )}
          </:item>
          <:item :if={@disconnect? && (@oauth_in_menu? || @token_in_menu?)} separator />
          <:item
            :if={@disconnect?}
            id={"remove-#{@system}"}
            icon="hero-trash-mini"
            danger
            phx-click="unlink"
            phx-value-system={@system}
            data-confirm={unlink_confirmation(@connection.kind, @system, @mod.label())}
          >
            {gettext("Disconnect")}
          </:item>
        </.dropdown>
      </div>
    </section>
    """
  end

  defp unlink_confirmation("broker", _, label),
    do:
      gettext("Disconnect %{system}? Switchboard deletes the token it created in %{system}.",
        system: label
      )

  defp unlink_confirmation("oauth", system, label) when system in ["rocketchat", "microsoft"],
    do: gettext("Disconnect %{system} from Switchboard?", system: label)

  defp unlink_confirmation("oauth", _, label),
    do:
      gettext("Disconnect %{system}? Switchboard revokes its access in %{system}.", system: label)

  defp unlink_confirmation(_, _, label),
    do: gettext("Remove the %{system} key from Switchboard?", system: label)

  attr :connection, :any, required: true
  attr :expiring, :boolean, default: false

  defp status_badge(assigns) do
    ~H"""
    <%= case @connection && if(@expiring and @connection.status == "ok", do: "expiring", else: @connection.status) do %>
      <% "expiring" -> %>
        <.badge tone="warning" dot>{gettext("Expires soon")}</.badge>
      <% "needs_reconnect" -> %>
        <.badge tone="warning" dot>{gettext("Needs reconnection")}</.badge>
      <% "ok" -> %>
        <.badge tone="success" dot>{gettext("Connected")}</.badge>
      <% "rejected" -> %>
        <.badge tone="danger" dot>{gettext("Key rejected")}</.badge>
      <% "error" -> %>
        <.badge tone="warning" dot>{gettext("Couldn't test")}</.badge>
      <% "untested" -> %>
        <.badge tone="warning" dot>{gettext("Not tested")}</.badge>
      <% _ -> %>
        <.badge>{gettext("Not connected")}</.badge>
    <% end %>
    """
  end

  defp identity_label(identity) do
    Enum.find_value(~w(email username name), fn key ->
      case identity[key] do
        value when is_binary(value) ->
          trimmed = String.trim(value)
          if trimmed != "", do: trimmed

        _ ->
          nil
      end
    end)
  end

  @doc false
  def system_icon("forgejo"), do: "hero-code-bracket-square"
  def system_icon("plane"), do: "hero-clipboard-document-check"
  def system_icon("argus"), do: "hero-bug-ant"
  def system_icon("outline"), do: "hero-book-open"
  def system_icon("rocketchat"), do: "hero-chat-bubble-left-right"
  def system_icon("microsoft"), do: "hero-envelope"
  def system_icon("github"), do: "hero-code-bracket"

  @impl true
  def handle_event("retry", _, socket), do: {:noreply, load(socket)}

  def handle_event("start_link", %{"system" => system}, socket),
    do: {:noreply, open_link(socket, system)}

  def handle_event("start_broker", _, socket) do
    if Connections.plane_broker?() and is_nil(socket.assigns.testing["plane"]) and
         !socket.assigns.link_pending,
       do: {:noreply, assign(socket, broker: :confirm)},
       else: {:noreply, socket}
  end

  def handle_event("cancel_broker", _, %{assigns: %{broker: :pending}} = socket),
    do: {:noreply, socket}

  def handle_event("cancel_broker", _, socket), do: {:noreply, assign(socket, broker: nil)}

  def handle_event("broker_use_token", _, %{assigns: %{broker: :pending}} = socket),
    do: {:noreply, socket}

  def handle_event("broker_use_token", _, socket),
    do: {:noreply, socket |> assign(broker: nil) |> open_link("plane")}

  def handle_event("broker_connect", _, %{assigns: %{broker: broker}} = socket)
      when broker == :confirm or (is_tuple(broker) and elem(broker, 0) == :error) do
    scope = socket.assigns.current_scope

    {:noreply,
     socket
     |> assign(broker: :pending)
     |> start_async(:broker, fn ->
       LiveWrite.run(fn ->
         case Connections.connect_plane(scope) do
           {:ok, connection} -> {:ok, connection.status}
           {:error, reason} when is_atom(reason) -> {:error, reason}
           {:error, _} -> {:error, :broker_unavailable}
         end
       end)
     end)}
  end

  def handle_event("broker_connect", _, socket), do: {:noreply, socket}

  def handle_event("cancel_link", _, socket) do
    {:noreply,
     socket
     |> cancel_async(:plane_check)
     |> assign(linking: nil, plane_check: nil, link_error: nil)}
  end

  def handle_event(
        "check_plane",
        %{"credential" => %{"token" => token} = params},
        %{assigns: %{linking: Switchboard.Upstreams.Plane, link_pending: false}} = socket
      )
      when is_binary(token) do
    scope = socket.assigns.current_scope
    socket = socket |> cancel_async(:plane_check) |> assign(link_error: nil, plane_check: nil)

    if String.trim(token) == "" do
      {:noreply, socket}
    else
      {:noreply,
       socket
       |> assign(:plane_check, :checking)
       |> start_async(:plane_check, fn -> Connections.validate_plane(scope, params) end)}
    end
  end

  def handle_event("check_plane", _, socket), do: {:noreply, socket}

  def handle_event(
        "link",
        %{"credential" => params},
        %{assigns: %{linking: mod, link_pending: false, current_scope: scope}} = socket
      )
      when not is_nil(mod) do
    {:noreply,
     socket
     |> cancel_async(:plane_check)
     |> assign(
       link_pending: true,
       link_error: nil,
       plane_check: nil,
       form: to_form(%{}, as: :credential)
     )
     |> update(:link_attempt, &(&1 + 1))
     |> start_async(:link, fn ->
       LiveWrite.run(fn ->
         case save_link(scope, mod, params) do
           {:ok, connection} -> {:ok, mod, connection.status}
           {:error, reason} when is_atom(reason) -> {:error, mod, reason}
           {:error, _} -> {:error, mod, :unavailable}
         end
       end)
     end)}
  end

  def handle_event("link", _, socket), do: {:noreply, socket}

  def handle_event("test", %{"system" => system}, socket) do
    scope = socket.assigns.current_scope

    {:noreply,
     connection_action(socket, :test, system, fn ->
       case Connections.test(scope, system) do
         {:ok, connection} -> {:ok, connection.status}
         error -> error
       end
     end)}
  end

  def handle_event("unlink", %{"system" => system}, socket) do
    scope = socket.assigns.current_scope

    {:noreply,
     connection_action(socket, :unlink, system, fn -> Connections.unlink(scope, system) end)}
  end

  defp open_link(%{assigns: %{link_pending: false}} = socket, system) do
    with {:ok, mod} <- Upstreams.fetch(system),
         true <- mod.fields() != [],
         nil <- socket.assigns.testing[system] do
      socket
      |> cancel_async(:plane_check)
      |> assign(
        linking: mod,
        link_error: nil,
        plane_check: nil,
        form: to_form(%{}, as: :credential)
      )
    else
      _ -> socket
    end
  end

  defp open_link(socket, _), do: socket

  defp save_link(scope, Switchboard.Upstreams.Plane, params),
    do: Connections.link_plane(scope, params)

  defp save_link(scope, mod, params), do: Connections.link(scope, mod.system(), params)

  defp plane_check_message(:checking), do: gettext("Checking your Plane token…")

  defp plane_check_message(:ok),
    do: gettext("Your token can access %{workspace}.", workspace: Plane.workspace())

  defp plane_check_message({:error, reason}), do: link_error(reason, Switchboard.Upstreams.Plane)

  defp connection_action(socket, action, system, run) do
    with {:ok, _} <- Upstreams.fetch(system),
         nil <- socket.assigns.testing[system],
         false <- socket.assigns.link_pending do
      socket
      |> update(:testing, &Map.put(&1, system, action))
      |> start_async({action, system}, fn -> LiveWrite.run(run) end)
    else
      _ -> socket
    end
  end

  @impl true
  def handle_async(:plane_check, result, %{assigns: %{plane_check: :checking}} = socket) do
    status =
      case result do
        {:ok, {:ok, _identity}} -> :ok
        {:ok, {:error, reason}} -> {:error, reason}
        {:exit, _} -> {:error, :unavailable}
      end

    {:noreply, assign(socket, :plane_check, status)}
  end

  def handle_async(:plane_check, _, socket), do: {:noreply, socket}

  def handle_async(:broker, {:ok, {:ok, _status}}, socket) do
    {:noreply,
     socket
     |> assign(broker: nil, linked_system: "plane")
     |> put_flash(:info, gettext("Plane connected."))
     |> load()}
  end

  def handle_async(:broker, {:ok, {:error, reason}}, socket),
    do: {:noreply, assign(socket, broker: {:error, reason})}

  def handle_async(:broker, _, socket),
    do: {:noreply, assign(socket, broker: {:error, :broker_unavailable})}

  def handle_async(:link, {:ok, {:ok, mod, status}}, socket) do
    {:noreply,
     socket
     |> assign(link_pending: false, linking: nil, linked_system: mod.system())
     |> put_flash(:info, linked_message(mod, status))
     |> load()}
  end

  def handle_async(:link, {:ok, {:error, mod, reason}}, socket),
    do: {:noreply, assign(socket, link_pending: false, link_error: link_error(reason, mod))}

  def handle_async(:link, {:exit, _}, socket),
    do: {:noreply, assign(socket, link_pending: false, link_error: link_error(:unavailable, nil))}

  def handle_async({action, system}, result, socket) when action in [:test, :unlink] do
    {kind, text} = action_message(action, system, result)

    {:noreply,
     socket
     |> update(:testing, &Map.delete(&1, system))
     |> put_flash(kind, text)
     |> load()}
  end

  defp action_message(:test, _, {:ok, {:ok, "ok"}}), do: {:info, gettext("The key works.")}

  defp action_message(:test, _, {:ok, {:ok, "rejected"}}),
    do: {:error, gettext("The key was rejected.")}

  defp action_message(:test, _, _),
    do: {:error, gettext("Couldn't reach the system. Try again later.")}

  defp action_message(:unlink, "github", {:ok, :ok}),
    do: {:info, gettext("GitHub disconnected; Switchboard's access was revoked in GitHub.")}

  defp action_message(:unlink, _, {:ok, :ok}), do: {:info, gettext("Key removed.")}

  defp action_message(:unlink, "plane", {:ok, {:ok, :not_revoked}}),
    do:
      {:error,
       gettext(
         "Disconnected from Switchboard, but its Plane token couldn't be deleted now. Delete it in Plane under Profile settings → API tokens."
       )}

  defp action_message(:unlink, _, {:ok, {:ok, :not_revoked}}),
    do:
      {:error,
       gettext(
         "Disconnected, but GitHub couldn't be reached to revoke Switchboard's access. Revoke it in your GitHub settings: %{url}",
         url: Switchboard.GitHub.app_settings_url()
       )}

  defp action_message(:unlink, _, {:ok, {:ok, :revocation_unsupported}}),
    do:
      {:error,
       gettext(
         "Disconnected from Switchboard. Revoke the grant in the upstream account settings."
       )}

  defp action_message(:unlink, _, _), do: {:error, gettext("Couldn't remove it.")}

  defp broker_error(:plane_user_not_found),
    do:
      gettext(
        "There is no Plane account with your email. Sign in to Plane once (or ask to be invited), or paste a personal token instead."
      )

  defp broker_error(:not_workspace_member),
    do:
      gettext(
        "Your Plane account is not a member of the workspace %{workspace}. Ask a Plane admin to add you.",
        workspace: Plane.workspace()
      )

  defp broker_error(:plane_user_inactive),
    do: gettext("Your Plane account is deactivated. Ask a Plane admin to reactivate it.")

  defp broker_error(:plane_user_is_bot),
    do:
      gettext(
        "The Plane account with your email is a bot account. Paste a personal token instead."
      )

  defp broker_error(:no_email),
    do:
      gettext(
        "Your Switchboard account has no email to find your Plane account by. Paste a personal token instead."
      )

  defp broker_error(:token_check_failed),
    do:
      gettext("Plane did not accept the new token. Try again, or paste a personal token instead.")

  defp broker_error(_),
    do:
      gettext(
        "Plane's token service can't be reached right now. Try again later, or paste a personal token instead."
      )

  defp linked_message(mod, "ok"),
    do:
      gettext("%{system} linked. You can delete the key from your computer.", system: mod.label())

  defp linked_message(mod, _),
    do:
      gettext("%{system} saved, but it couldn't be tested now. Test it again later.",
        system: mod.label()
      )

  defp link_error(:rejected, mod),
    do: gettext("%{system} rejected this key. Check it and try again.", system: mod.label())

  defp link_error(:identity_mismatch, _),
    do: gettext("This Plane token belongs to a different account.")

  defp link_error(:wrong_workspace, _),
    do:
      gettext("This token cannot access the Plane workspace %{workspace}.",
        workspace: Plane.workspace()
      )

  defp link_error(reason, Switchboard.Upstreams.Plane)
       when reason not in [:missing_fields, :invalid_format],
       do: gettext("Plane could not verify the token. Try again.")

  defp link_error(:missing_fields, _), do: gettext("Fill in every field.")

  defp link_error(:invalid_format, mod),
    do: gettext("That doesn't look like a %{system} key.", system: mod.label())

  defp link_error(_, _), do: gettext("Couldn't save the key.")
end
