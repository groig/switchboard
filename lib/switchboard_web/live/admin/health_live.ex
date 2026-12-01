defmodule SwitchboardWeb.Admin.HealthLive do
  @moduledoc "Admin: is each upstream reachable from Switchboard, and how fast."
  use SwitchboardWeb, :live_view

  alias Switchboard.Upstreams

  @impl true
  def mount(_params, _session, socket) do
    {:ok, socket |> assign(:page_title, gettext("Upstream health")) |> check_all()}
  end

  defp key(mod), do: String.to_existing_atom(mod.system())

  defp check_all(socket), do: Enum.reduce(Upstreams.health_adapters(), socket, &check(&2, &1))

  defp check(socket, mod) do
    key = key(mod)

    assign_async(
      socket,
      key,
      fn ->
        result = Upstreams.check_health(mod)
        breaker = Upstreams.Guard.status()[key]
        {:ok, %{key => Map.put(result, :breaker, breaker)}}
      end,
      reset: true
    )
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} active={:admin_health}>
      <:crumb>{gettext("Admin")}</:crumb>
      <:crumb>{gettext("Upstream health")}</:crumb>
      <Layouts.page_header
        title={gettext("Upstream health")}
        lead={gettext("Reachability from the Switchboard server.")}
      >
        <:actions>
          <.button
            id="recheck"
            size="sm"
            icon="hero-arrow-path-mini"
            phx-click="recheck"
            loading={Enum.any?(Upstreams.health_adapters(), &assigns[key(&1)].loading)}
            phx-disable-with={gettext("Checking…")}
          >
            {gettext("Check again")}
          </.button>
        </:actions>
      </Layouts.page_header>

      <div id="health" class="grid gap-3 sm:grid-cols-2">
        <.card
          :for={mod <- Upstreams.health_adapters()}
          id={"health-card-#{mod.system()}"}
          title={mod.label()}
          class="min-h-28"
        >
          <div aria-live="polite">
            <.async_result :let={result} assign={assigns[key(mod)]}>
              <:loading>
                <div id={"health-skeleton-#{mod.system()}"} role="status" class="space-y-2">
                  <span class="sr-only">{gettext("Checking…")}</span>
                  <.skeleton class="h-3.5 w-24" />
                  <.skeleton class="h-3 w-40" />
                </div>
              </:loading>
              <:failed>
                <.load_error id={"health-error-#{mod.system()}"} value={mod.system()} />
              </:failed>

              <div id={"health-#{result.system}"} class="space-y-1.5">
                <div class="flex flex-wrap items-center gap-2">
                  <.badge tone={if(result.status == :up, do: "success", else: "danger")} dot>
                    {if(result.status == :up, do: gettext("Up"), else: gettext("Down"))}
                  </.badge>
                  <.badge :if={result.breaker == :open} tone="danger" id={"breaker-#{result.system}"}>
                    {gettext("Breaker open")}
                  </.badge>
                  <.badge
                    :if={result.breaker == :half_open}
                    tone="warning"
                    id={"breaker-#{result.system}"}
                  >
                    {gettext("Recovering")}
                  </.badge>
                  <span class="text-xs text-fg-muted tabular-nums">
                    {result.detail}<span :if={result.ms}> · {result.ms} ms</span>
                  </span>
                </div>
                <p class="truncate font-mono text-2xs text-fg-subtle">{result.url}</p>
                <.load_error
                  :if={result.status == :down}
                  id={"health-error-#{result.system}"}
                  value={result.system}
                >
                  {gettext("Switchboard couldn’t reach this service.")}
                </.load_error>
              </div>
            </.async_result>
          </div>
        </.card>
      </div>
    </Layouts.app>
    """
  end

  @impl true
  def handle_event("recheck", _params, socket), do: {:noreply, check_all(socket)}

  def handle_event("retry", %{"panel" => system}, socket) do
    case Enum.find(Upstreams.health_adapters(), &(&1.system() == system)) do
      nil -> {:noreply, socket}
      mod -> {:noreply, check(socket, mod)}
    end
  end
end
