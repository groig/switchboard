defmodule Switchboard.Connections.OAuthCredential do
  @moduledoc "A reference to a person’s current upstream grant. Contains no tokens."

  @enforce_keys [:connection_id, :grant_id, :system]
  defstruct [:connection_id, :grant_id, :system, :subject]
end
