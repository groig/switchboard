defmodule SwitchboardWeb.ChatQuotaController do
  use SwitchboardWeb, :controller

  def show(conn, _) do
    conn = put_resp_header(conn, "cache-control", "private, no-store")

    case Switchboard.Tools.run(conn.assigns.current_scope, "chat_quota", %{}) do
      {:ok, text} ->
        conn |> put_resp_content_type("application/json") |> send_resp(200, last_line(text))

      {:error, message} ->
        case Jason.decode(last_line(message)) do
          {:ok, %{"error" => "rate_limited", "wait_ms" => ms} = retry} ->
            conn
            |> put_resp_header("retry-after", to_string(ceil(ms / 1000)))
            |> put_status(429)
            |> json(retry)

          _ ->
            conn |> put_status(403) |> json(%{error: message})
        end
    end
  end

  # Tools can prepend a maintenance notice.
  defp last_line(message), do: message |> String.split("\n") |> List.last()
end
