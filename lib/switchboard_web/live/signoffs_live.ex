defmodule SwitchboardWeb.SignoffsLive do
  @moduledoc "Review a Plane scope, send it to a signer, and see your recent requests."
  use SwitchboardWeb, :live_view

  alias Phoenix.LiveView.AsyncResult
  alias Switchboard.{Controls, Signoffs}
  alias SwitchboardWeb.Format

  @requester_line "Solicitante: reviewer@example.com"

  @impl true
  def mount(_params, _session, socket) do
    enabled? = Signoffs.enabled?()

    if connected?(socket) and enabled? and socket.assigns.live_action == :index do
      Signoffs.subscribe(socket.assigns.current_scope.user.id)
    end

    {:ok,
     socket
     |> assign(:enabled?, enabled?)
     |> assign(:blocked?, enabled? and write_blocked?())
     |> assign(:preview, nil)
     |> assign(:requesting, false)
     |> assign(:feed, AsyncResult.loading())
     |> assign(:error, nil)
     |> assign(:form, to_form(%{}, as: :signoff))
     |> stream(:signoffs, [])}
  end

  @impl true
  def handle_params(_params, _uri, %{assigns: %{live_action: :index}} = socket) do
    {:noreply,
     socket
     |> assign(:page_title, gettext("My sign-offs"))
     |> load_signoffs()}
  end

  def handle_params(params, _uri, socket) do
    task = params["task"]

    socket =
      socket
      |> assign(:page_title, gettext("Request a sign-off"))
      |> assign(:task_form, to_form(%{"task" => task}, as: :lookup))
      |> assign(:preview, nil)
      |> assign(:error, nil)

    socket =
      if socket.assigns.enabled? and is_binary(task) and task != "" do
        load_preview(socket, task)
      else
        socket
      end

    {:noreply, socket}
  end

  defp load_signoffs(socket) do
    scope = socket.assigns.current_scope
    start_async(socket, :signoffs, fn -> Signoffs.list_own(scope) end)
  end

  @impl true
  def handle_info(:signoffs_changed, socket), do: {:noreply, load_signoffs(socket)}
  def handle_info(_, socket), do: {:noreply, socket}

  @doc false
  def handle_controls_changed(socket), do: assign(socket, :blocked?, write_blocked?())

  defp write_blocked? do
    Controls.read_only?() or not Controls.tool_enabled?("request_signoff")
  end

  defp load_preview(socket, task) do
    scope = socket.assigns.current_scope

    socket
    |> assign(:preview, :loading)
    |> start_async(:preview, fn -> Signoffs.preview(scope, task) end)
  end

  @impl true
  def handle_async(
        :preview,
        {:ok, {:ok, preview}},
        %{assigns: %{live_action: :new, preview: :loading}} = socket
      ) do
    defaults = Map.take(preview.defaults, ["summary", "criteria"])

    defaults =
      case preview.requester do
        {name, email} -> Map.merge(defaults, %{"signer_name" => name, "signer_email" => email})
        _ -> defaults
      end

    {:noreply,
     socket
     |> assign(:preview, preview)
     |> assign(:requester_line, @requester_line)
     |> assign(:form, to_form(defaults, as: :signoff))}
  end

  def handle_async(:preview, {:ok, {:error, reason}}, %{assigns: %{preview: :loading}} = socket),
    do: {:noreply, assign(socket, preview: nil, error: reason)}

  def handle_async(:preview, {:exit, _reason}, %{assigns: %{preview: :loading}} = socket),
    do: {:noreply, assign(socket, preview: nil, error: :load_failed)}

  def handle_async(:preview, _result, socket), do: {:noreply, socket}

  def handle_async(:signoffs, {:ok, rows}, socket) do
    {:noreply,
     socket
     |> update(:feed, &AsyncResult.ok(&1, true))
     |> stream(:signoffs, rows, reset: true)}
  end

  def handle_async(:signoffs, {:exit, _}, socket),
    do: {:noreply, update(socket, :feed, &AsyncResult.failed(&1, :unavailable))}

  def handle_async(:request, {:ok, {:ok, signoff, result}}, socket) do
    {:noreply,
     socket
     |> put_flash(:info, request_message(result, signoff.scope_version))
     |> push_navigate(to: ~p"/signoffs")}
  end

  def handle_async(:request, {:ok, {:error, :scope_changed}}, socket) do
    {:noreply,
     socket
     |> assign(error: :scope_changed, requesting: false)
     |> load_preview(socket.assigns.form[:id].value)}
  end

  def handle_async(:request, result, socket) do
    error =
      case result do
        {:ok, {:error, reason}} -> reason
        {:exit, _} -> :request_failed
      end

    {:noreply, assign(socket, requesting: false, error: error)}
  end

  @impl true
  def handle_event(
        "load",
        %{"lookup" => %{"task" => task}},
        %{assigns: %{requesting: false}} = socket
      )
      when is_binary(task) do
    {:noreply, push_patch(socket, to: ~p"/signoffs/new?#{%{task: String.trim(task)}}")}
  end

  def handle_event("load", _, socket), do: {:noreply, socket}

  def handle_event("retry_signoffs", _, socket),
    do: {:noreply, socket |> update(:feed, &AsyncResult.loading/1) |> load_signoffs()}

  def handle_event(
        "request",
        %{"signoff" => params},
        %{assigns: %{preview: %{id: id, hash: hash}, requesting: false, current_scope: scope}} =
          socket
      ) do
    args =
      params
      |> Map.take(["summary", "criteria", "signer_email", "signer_name"])
      |> Map.put("id", id)

    {:noreply,
     socket
     |> assign(requesting: true, error: nil, form: to_form(args, as: :signoff))
     |> start_async(:request, fn ->
       SwitchboardWeb.LiveWrite.run(fn -> Signoffs.request_from_web(scope, args, hash) end)
     end)}
  end

  def handle_event("request", _params, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} active={:signoffs}>
      <:crumb>
        <.link navigate={~p"/signoffs"} class="hover:text-fg">{gettext("My sign-offs")}</.link>
      </:crumb>
      <Layouts.page_header title={@page_title}>
        <:actions>
          <.button
            :if={@enabled? && @live_action == :index}
            id="new-signoff"
            navigate={~p"/signoffs/new"}
            icon="hero-plus"
            variant="primary"
          >
            {gettext("Request a sign-off")}
          </.button>
        </:actions>
      </Layouts.page_header>

      <%= cond do %>
        <% !@enabled? -> %>
          <.card id="signoffs-unavailable">
            <.empty_state
              icon="hero-clipboard-document-check"
              title={gettext("Sign-offs are unavailable")}
            >
              {gettext("An administrator can enable DocuSeal for this Switchboard.")}
            </.empty_state>
          </.card>
        <% @live_action == :index -> %>
          <.loading_rows :if={@feed.loading} id="signoffs-loading" />
          <.load_error :if={@feed.failed} id="signoffs-error" event="retry_signoffs" />
          <.table :if={@feed.ok?} id="signoffs-list" rows={@streams.signoffs}>
            <:col :let={{_id, signoff}} label={gettext("Task")}>
              <.link href={signoff.task_url} class="font-medium text-accent-fg hover:underline">
                {signoff.task_id}
              </.link>
            </:col>
            <:col :let={{_id, signoff}} label={gettext("Scope version")}>
              <span class="font-mono text-fg-muted">v{signoff.scope_version}</span>
            </:col>
            <:col :let={{_id, signoff}} label={gettext("Signer")}>
              {signoff.signer_name || signoff.signer_email}
            </:col>
            <:col :let={{_id, signoff}} label={gettext("Status")}>
              <div aria-live="polite">
                <.badge
                  id={"signoff-state-#{signoff.id}-#{signoff.status}"}
                  tone={tone(signoff.status)}
                  class="ui-enter-row"
                >
                  {status(signoff)}
                </.badge>
              </div>
            </:col>
            <:col :let={{_id, signoff}} label={gettext("Requested")}>
              <span class="text-fg-muted tabular-nums">
                {Format.datetime(signoff.inserted_at, @current_scope)}
              </span>
            </:col>
            <:empty>
              <.empty_state icon="hero-clipboard-document-check" title={gettext("No sign-offs yet")}>
                {gettext("Request a signature when a task’s scope is ready for review.")}
              </.empty_state>
            </:empty>
          </.table>
        <% true -> %>
          <.form
            for={@task_form}
            id="signoff-task-form"
            phx-submit="load"
            class="mb-5 flex max-w-sm items-end gap-2"
          >
            <.input
              field={@task_form[:task]}
              type="text"
              label={gettext("Plane task")}
              placeholder="PROJ-123"
              maxlength="20"
              required
              wrapper_class="min-w-0 flex-1"
            />
            <.button
              type="submit"
              id="signoff-load"
              disabled={@requesting}
              loading={@preview == :loading}
              phx-disable-with={gettext("Loading…")}
            >{gettext("Load task")}</.button>
          </.form>

          <p
            :if={@error}
            id="signoff-error"
            role="alert"
            class="mb-4 rounded-lg border border-border bg-warning-soft px-4 py-3 text-sm text-warning-fg"
          >
            {error_message(@error)}
            <.link
              :if={@error in [{:plane, :not_connected}, {:plane, :rejected}, {:plane, :unauthorized}]}
              navigate={~p"/connections#connection-plane"}
              class="ml-1 underline"
            >
              {gettext("Plane connection")}
            </.link>
          </p>

          <div :if={@preview == :loading} id="signoff-loading" role="status">
            <span class="sr-only">{gettext("Loading task scope…")}</span>
            <div class="grid gap-5 lg:grid-cols-2">
              <.skeleton class="h-64 w-full" />
              <.skeleton class="h-64 w-full" />
            </div>
          </div>

          <div :if={is_map(@preview)} class="grid items-start gap-5 lg:grid-cols-2">
            <.card id="signoff-preview" title={gettext("Task scope")}>
              <div class="space-y-4">
                <.link href={@preview.url} class="text-sm font-medium text-accent-fg hover:underline">
                  {@preview.id}
                </.link>
                <pre
                  id="signoff-scope"
                  class="max-h-80 overflow-auto [overflow-wrap:anywhere] whitespace-pre-wrap rounded-md bg-inset p-3 font-sans text-sm leading-relaxed text-fg"
                >{@preview.readable}</pre>
                <dl class="space-y-1">
                  <dt class="text-xs font-medium text-fg-muted">{gettext("Scope SHA-256")}</dt>
                  <dd id="signoff-hash" class="font-mono text-xs break-all text-fg">
                    {@preview.hash}
                  </dd>
                </dl>
                <details :if={@preview.text != @preview.readable}>
                  <summary class="cursor-pointer text-xs font-medium text-fg-muted">
                    {gettext("Exact text used for the hash")}
                  </summary>
                  <pre class="mt-2 max-h-48 overflow-auto [overflow-wrap:anywhere] whitespace-pre-wrap rounded-md bg-inset p-3 font-mono text-xs text-fg-muted">{@preview.text}</pre>
                </details>
              </div>
            </.card>

            <.card id="signoff-details" title={gettext("Signature request")}>
              <p :if={@blocked?} id="signoff-blocked" class="mb-3 text-sm text-warning-fg">
                {gettext("An administrator has paused new sign-off requests.")}
              </p>
              <.form for={@form} id="signoff-request-form" phx-submit="request" class="space-y-4">
                <%= case @preview.requester do %>
                  <% {_name, _email} -> %>
                    <p id="signoff-requester-source" class="text-sm text-fg-muted">
                      {gettext("Signer details from the task's Solicitante line.")}
                    </p>
                  <% :ambiguous -> %>
                    <p id="signoff-requester-hint" class="text-sm text-fg-muted">
                      {gettext(
                        "The task lists different requester emails. Keep one line like %{line}.",
                        line: @requester_line
                      )}
                    </p>
                  <% nil -> %>
                    <p id="signoff-requester-hint" class="text-sm text-fg-muted">
                      {gettext("Add a line to the task description like %{line}.",
                        line: @requester_line
                      )}
                    </p>
                <% end %>
                <.input
                  field={@form[:signer_email]}
                  type="email"
                  label={gettext("Signer email")}
                  autocomplete="email"
                  maxlength="254"
                  required
                />
                <.input
                  field={@form[:signer_name]}
                  type="text"
                  label={gettext("Signer name (optional)")}
                  autocomplete="name"
                  maxlength="200"
                />
                <.input
                  field={@form[:summary]}
                  type="textarea"
                  label={gettext("Summary")}
                  maxlength="5000"
                />
                <.input
                  field={@form[:criteria]}
                  type="textarea"
                  label={gettext("Acceptance criteria")}
                  maxlength="5000"
                />
                <p class="text-sm text-fg-muted">
                  {gettext(
                    "DocuSeal emails the signer. Switchboard posts a comment on the task as you."
                  )}
                </p>
                <div class="flex justify-end">
                  <.button
                    id="signoff-send"
                    type="submit"
                    variant="primary"
                    icon="hero-paper-airplane"
                    disabled={@blocked? || @requesting}
                    loading={@requesting}
                    phx-disable-with={gettext("Sending…")}
                  >
                    {gettext("Send signature request")}
                  </.button>
                </div>
              </.form>
            </.card>
          </div>
      <% end %>
    </Layouts.app>
    """
  end

  defp status(%{status: "sent", submission_id: nil}), do: gettext("Awaiting send confirmation")
  defp status(%{status: "sent"}), do: gettext("Pending")
  defp status(%{status: "signed"}), do: gettext("Approved")
  defp status(%{status: "changes_requested"}), do: gettext("Changes requested")
  defp status(%{status: "rejected", decision: "Declined"}), do: gettext("Declined")
  defp status(%{status: "rejected"}), do: gettext("Rejected")
  defp status(%{status: "expired"}), do: gettext("Expired")
  defp status(%{status: "cancelled"}), do: gettext("Cancelled")

  defp tone("signed"), do: "success"
  defp tone(status) when status in ["changes_requested", "rejected"], do: "warning"
  defp tone("sent"), do: "accent"
  defp tone(_), do: "neutral"

  defp request_message(:pending, version),
    do: gettext("A signature is already pending for scope v%{version}.", version: version)

  defp request_message(:send_unconfirmed, version),
    do:
      gettext("Switchboard is checking whether DocuSeal sent the request for scope v%{version}.",
        version: version
      )

  defp request_message(:comment_unconfirmed, version),
    do:
      gettext("Requested a signature for scope v%{version}. The Plane comment is unconfirmed.",
        version: version
      )

  defp request_message(:sent, version),
    do: gettext("Requested a signature for scope v%{version}.", version: version)

  defp error_message(:scope_changed),
    do: gettext("The task scope changed. Review it before sending again.")

  defp error_message(:request_failed),
    do: gettext("Couldn’t confirm the request. Check My sign-offs before trying again.")

  defp error_message(:invalid_task), do: gettext("Enter a Plane task ID, such as PROJ-123.")
  defp error_message(:invalid_signer), do: gettext("Enter a valid signer email and name.")

  defp error_message(:details_too_long),
    do: gettext("Use up to 5,000 characters per document field.")

  defp error_message(:rate_limited), do: gettext("Too many requests. Try again shortly.")

  defp error_message(reason) when reason in [:disabled, :read_only],
    do: gettext("An administrator has paused new sign-off requests.")

  defp error_message(:not_configured), do: gettext("Sign-offs are unavailable")

  defp error_message({:plane, reason}) when reason in [:not_connected, :rejected, :unauthorized],
    do: gettext("Link your Plane account to read the task.")

  defp error_message({:plane, reason}) when reason in [:not_found, :forbidden],
    do: gettext("The task could not be found with your Plane account.")

  defp error_message({:docuseal, :invalid_template}),
    do: gettext("The DocuSeal template is missing a required field or signer role.")

  defp error_message({:docuseal, _reason}), do: gettext("DocuSeal could not confirm the request.")

  defp error_message(_reason),
    do: gettext("The task scope could not be loaded. Try again shortly.")
end
