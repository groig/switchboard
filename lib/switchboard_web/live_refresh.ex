defmodule SwitchboardWeb.LiveRefresh do
  @moduledoc false

  import Phoenix.Component, only: [assign: 3]

  # Coalesce bursts of notifications into a single query per open view.
  def schedule(socket, message, delay) do
    if socket.assigns[:refresh_timer] do
      socket
    else
      assign(socket, :refresh_timer, Process.send_after(self(), message, delay))
    end
  end

  def clear(socket) do
    if ref = socket.assigns[:refresh_timer], do: Process.cancel_timer(ref)
    assign(socket, :refresh_timer, nil)
  end
end
