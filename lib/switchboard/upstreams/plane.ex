defmodule Switchboard.Upstreams.Plane do
  @moduledoc "Plane (v1.4): a personal API key, sent as `X-API-Key`."
  @behaviour Switchboard.Upstream
  use Gettext, backend: SwitchboardWeb.Gettext

  alias Switchboard.Upstreams

  @impl true
  def system, do: "plane"
  @impl true
  def label, do: "Plane"

  @impl true
  # Plane 1.4 moved personal tokens to the profile settings (the old workspace path redirects).
  def key_url, do: Upstreams.base_url(:plane) <> "/settings/profile/api-tokens"

  @impl true
  def permissions,
    do: gettext("A personal access token. It acts as you, with your own workspace role.")

  @impl true
  def fields, do: [%{name: "token", label: gettext("API key"), secret?: true}]

  @impl true
  def whoami(%{"token" => token}) do
    with {:ok, %{body: %{} = me}} <-
           Upstreams.request(:plane, url: "/api/v1/users/me/", headers: [{"x-api-key", token}])
           |> Upstreams.classify() do
      {:ok, identity(me)}
    else
      {:ok, _} -> {:error, :unexpected_response}
      error -> error
    end
  end

  @doc false
  def identity(me) do
    %{
      "username" => me["display_name"],
      "email" => me["email"],
      "name" =>
        [me["first_name"], me["last_name"]]
        |> Enum.reject(&(&1 in [nil, ""]))
        |> Enum.join(" ")
    }
  end
end
