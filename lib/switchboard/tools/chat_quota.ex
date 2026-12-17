defmodule Switchboard.Tools.ChatQuota do
  @moduledoc "Passive snapshots of the caller's tool limits and shared chat routes."
  use Switchboard.Tools.Support
  alias Switchboard.RocketChat.Quota

  @impl true
  def name, do: "chat_quota"
  @impl true
  def title, do: "Chat quota"
  @impl true
  def description,
    do:
      "Check your chat tool limits, shared route budgets and last observed Rocket.Chat windows. JSON on the final line. Null means unknown or inapplicable. No chat calls. Wait for the latest applicable next_retry_at before retrying."

  @impl true
  def annotations, do: %{read_only: true, open_world: false}
  @impl true
  def connections, do: []
  @impl true
  def input_schema, do: %{"type" => "object", "properties" => %{}}
  @impl true
  def sensitive_args, do: :all
  @impl true
  def example,
    do: %{
      args: %{},
      output:
        ~s({"tools":[{"tool":"chat_read","layer":"tool","refill":"continuous",...}],"routes":[...]})
    }

  @impl true
  def call(scope, %{}), do: {:ok, Jason.encode!(Quota.snapshot(scope))}
end
