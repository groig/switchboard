defmodule SwitchboardWeb.Plugs.DocusealHook do
  @moduledoc "Authenticates DocuSeal's POST before parsing and queues a submission refresh."
  import Plug.Conn

  alias Switchboard.{Connections, DocuSeal}
  alias Switchboard.Signoffs.Refresh

  @max_body 1_000_000
  @form_events ~w(form.completed form.declined)
  @submission_events ~w(submission.created submission.completed submission.expired submission.archived)

  def init(opts), do: opts

  def call(%Plug.Conn{path_info: ["hooks", "docuseal"]} = conn, _opts) do
    conn |> handle() |> halt()
  end

  def call(conn, _opts), do: conn

  defp handle(conn) do
    with {:ok, %{webhook_header: header}} <- DocuSeal.settings(),
         true <- Connections.valid_docuseal_webhook?(get_req_header(conn, header)),
         :ok <- post_only(conn),
         :ok <- json_only(conn),
         {:ok, body, conn} <- read(conn) do
      case enqueue(body) do
        :ok -> reply(conn, 202, "accepted")
        {:error, :bad_body} -> reply(conn, 400, "bad request")
        {:error, _} -> reply(conn, 503, "try again later")
      end
    else
      {:error, :not_configured} -> reply(conn, 503, "webhook not configured")
      false -> reply(conn, 401, "bad webhook secret")
      {:error, :method} -> conn |> put_resp_header("allow", "POST") |> reply(405, "POST only")
      {:error, :media_type} -> reply(conn, 415, "use application/json")
      {:error, :too_large, conn} -> reply(conn, 413, "too large")
      {:error, :bad_body} -> reply(conn, 400, "bad request")
    end
  end

  defp post_only(%{method: "POST"}), do: :ok
  defp post_only(_), do: {:error, :method}

  defp json_only(conn) do
    case get_req_header(conn, "content-type") do
      [type] ->
        case Plug.Conn.Utils.media_type(type) do
          {:ok, "application", "json", _} -> :ok
          _ -> {:error, :media_type}
        end

      _ ->
        {:error, :media_type}
    end
  end

  defp read(conn) do
    case read_body(conn, length: @max_body, read_length: 64_000, read_timeout: 5_000) do
      {:ok, body, conn} -> {:ok, body, conn}
      {:more, _body, conn} -> {:error, :too_large, conn}
      {:error, _} -> {:error, :bad_body}
    end
  end

  defp enqueue(body) do
    with {:ok, %{"event_type" => event, "data" => data} = payload} when is_map(data) <-
           Jason.decode(body) do
      case submission_id(event, data) do
        :ignored ->
          :ok

        {:ok, id} ->
          case Oban.insert(Refresh.new(%{submission_id: id, event_id: event_id(payload, body)})) do
            {:ok, _job} -> :ok
            error -> error
          end

        {:error, _} ->
          {:error, :bad_body}
      end
    else
      _ -> {:error, :bad_body}
    end
  end

  defp submission_id(event, data) when event in @submission_events,
    do: DocuSeal.positive_id(data["id"])

  defp submission_id(event, data) when event in @form_events do
    nested = if is_map(data["submission"]), do: data["submission"]["id"]
    DocuSeal.positive_id(data["submission_id"] || nested)
  end

  defp submission_id(_event, _data), do: :ignored

  # DocuSeal 3.3.7 usually sends no event id. A digest identifies the exact delivery without
  # keeping the body (which can contain signer data), and never replaces the API refresh.
  defp event_id(payload, body) do
    case payload["event_id"] || payload["id"] do
      id when is_integer(id) ->
        Integer.to_string(id)

      id when is_binary(id) and byte_size(id) in 1..128 ->
        if id =~ ~r/\A[A-Za-z0-9_.:-]+\z/, do: id, else: digest(body)

      _ ->
        digest(body)
    end
  end

  defp digest(body), do: :crypto.hash(:sha256, body) |> Base.encode16(case: :lower)

  defp reply(conn, status, text),
    do: conn |> put_resp_content_type("text/plain") |> send_resp(status, text)
end
