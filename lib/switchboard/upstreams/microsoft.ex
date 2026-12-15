defmodule Switchboard.Upstreams.Microsoft do
  @moduledoc "Optional Microsoft 365 connection using the person's delegated OAuth grant."
  @behaviour Switchboard.Upstream
  use Gettext, backend: SwitchboardWeb.Gettext

  alias Switchboard.Connections.OAuthClient

  @impl true
  def system, do: "microsoft"
  @impl true
  def label, do: "Microsoft"
  @impl true
  def enabled?, do: match?({:ok, _}, OAuthClient.fetch(system()))
  @impl true
  def optional?, do: true
  @impl true
  def key_url, do: nil
  @impl true
  def fields, do: []
  @impl true
  def permissions,
    do:
      gettext(
        "Search and read your own Microsoft 365 mail. Switchboard cannot send or change messages."
      )

  @impl true
  def whoami(credential), do: Switchboard.Microsoft.identity(credential)
end
