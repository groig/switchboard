defmodule SwitchboardWeb.AuditFeed do
  @moduledoc false

  import Phoenix.Component, only: [assign: 2, update: 3]
  import Phoenix.LiveView

  alias Phoenix.LiveView.AsyncResult
  alias Switchboard.Audit

  @page 50

  def init(socket, visibility) do
    if connected?(socket) do
      case visibility do
        :own -> Audit.subscribe_user(socket.assigns.current_scope.user.id)
        :admin -> Audit.subscribe_admin()
      end
    end

    socket
    |> assign(
      visibility: visibility,
      feed: AsyncResult.loading(),
      buffered: [],
      cursor: nil,
      more?: false
    )
    |> stream(:events, [])
  end

  def load(socket, mode) do
    %{filters: filters, current_scope: scope, visibility: visibility} = socket.assigns
    cursor = if mode == :reset, do: nil, else: socket.assigns.cursor

    feed =
      if mode == :reset, do: AsyncResult.loading(), else: AsyncResult.loading(socket.assigns.feed)

    filters =
      for {key, value} <- filters,
          into: %{before: cursor},
          do: {String.to_existing_atom(key), value}

    buffered =
      if mode == :reset,
        do: Enum.filter(socket.assigns.buffered, &Audit.matches?(&1, socket.assigns.filters)),
        else: []

    socket
    |> assign(
      feed: feed,
      load_mode: mode,
      buffered: buffered,
      more?: mode == :more and socket.assigns.more?
    )
    |> start_async(:feed, fn ->
      events =
        case visibility do
          :own -> Audit.list_mine(scope, filters, limit: @page)
          :admin -> Audit.list(filters, limit: @page)
        end

      {events, mode}
    end)
  end

  def loaded(socket, {:ok, {events, mode}}) do
    cursor = cursor_of(List.last(events)) || if(mode == :more, do: socket.assigns.cursor)
    buffer = socket.assigns.buffered

    rows =
      if mode == :reset do
        (buffer ++ events)
        |> Enum.uniq_by(& &1.id)
        |> Enum.sort_by(&{DateTime.to_unix(&1.at, :microsecond), &1.id}, :desc)
      else
        events
      end

    socket
    |> assign(
      feed: AsyncResult.ok(socket.assigns.feed, true),
      cursor: cursor,
      more?: length(events) == @page,
      buffered: []
    )
    |> stream(:events, rows, reset: mode == :reset)
  end

  def loaded(socket, {:exit, _}),
    do: update(socket, :feed, &AsyncResult.failed(&1, :unavailable))

  def insert(socket, event) do
    if Audit.matches?(event, socket.assigns.filters) do
      if socket.assigns.feed.ok? do
        stream_insert(socket, :events, event, at: 0)
      else
        update(socket, :buffered, &Enum.take([event | &1], @page))
      end
    else
      socket
    end
  end

  defp cursor_of(nil), do: nil
  defp cursor_of(event), do: {event.at, event.id}
end
