defmodule Switchboard.Upstreams.RocketChat do
  @moduledoc """
  Rocket.Chat (8.x): a personal access token plus the user id, sent as
  `X-Auth-Token` and `X-User-Id`. Used only for messages the person approves.
  """
  @behaviour Switchboard.Upstream
  use Gettext, backend: SwitchboardWeb.Gettext

  alias Switchboard.Upstreams

  @impl true
  def system, do: "rocketchat"
  @impl true
  def label, do: "Rocket.Chat"
  @impl true
  def key_url, do: Upstreams.base_url(:rocketchat) <> "/account/tokens"

  @impl true
  def permissions,
    do:
      gettext(
        "A personal access token (tick \"Ignore Two Factor Authentication\") and your user id, both shown once when you create it."
      )

  @impl true
  def fields do
    [
      %{name: "user_id", label: gettext("User id"), secret?: false},
      %{name: "token", label: gettext("Access token"), secret?: true}
    ]
  end

  @impl true
  def whoami(credential) do
    with {:ok, %{"username" => username} = me} <- Switchboard.RocketChat.me(credential) do
      email =
        case me["emails"] do
          [%{"address" => address} | _] -> address
          _ -> nil
        end

      {:ok,
       %{"username" => username, "email" => email, "name" => me["name"], "user_id" => me["_id"]}}
    else
      {:ok, _} -> {:error, :unexpected_response}
      {:error, :forbidden} -> {:error, :unauthorized}
      error -> error
    end
  end
end
