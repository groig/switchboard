defmodule Switchboard.Repos.Review do
  @moduledoc "Uncached, caller-authorized review requests and bounded lossless text pages."
  alias Switchboard.{Cursor, Repos, Untrusted, Upstreams}

  def schema do
    schema = Switchboard.Tools.PrStatus.input_schema()
    put_in(schema, ["properties", "cursor"], cursor_schema())
  end

  def cursor_schema,
    do: %{
      "type" => "string",
      "description" => "Repeat the same arguments with this opaque continuation."
    }

  def pull(scope, tool, args, read) do
    run(scope, tool, args, fn ref, binding, position ->
      number = args["number"] || ref.pr

      if is_integer(number) and number > 0 and ref.pr in [nil, number] do
        path = "/pulls/#{number}"

        with {:ok, before} <- revision(scope, ref, path),
             true <- (is_nil(position) or position.revision == before) || {:error, :changed},
             {:ok, result} <- read.(ref, path, binding, before, position),
             {:ok, after_read} <- revision(scope, ref, path),
             true <- before == after_read || {:error, :changed} do
          {:ok, result}
        end
      else
        {:error, "Give a positive number or a matching pull request URL."}
      end
    end)
  end

  def run(scope, tool, args, read) do
    with {:ok, ref} <- Repos.resolve(args["repo"]),
         true <-
           (ref.owner not in [".", ".."] and ref.name not in [".", ".."]) ||
             {:error, Repos.usage()} do
      action = fn canonical ->
        binding = Cursor.bind(scope, canonical, tool, args)

        with {:ok, position} <- Cursor.get(binding, args["cursor"]) do
          read.(canonical, binding, position)
        end
      end

      case Repos.read(scope, ref, action) do
        {:ok, %{structured: _} = result, _canonical} ->
          {:ok, result}

        {:ok, body, canonical} ->
          notes = Repos.rename_notes(ref, canonical)
          {:ok, Enum.join(notes ++ [body], "\n")}

        {:error, :not_found, canonical} ->
          {:error,
           Repos.missing(
             scope,
             canonical,
             "Requested review, commit or file was not found or is inaccessible."
           )}

        {:error, reason, canonical} ->
          {:error, problem(canonical, reason)}
      end
    end
  end

  defp problem(_, reason) when is_binary(reason), do: reason

  defp problem(_, :changed),
    do: "The revision or page changed. Discard this scan and restart without cursor."

  defp problem(_, :partial),
    do: "Provider returned partial or truncated content. No complete result is available."

  defp problem(_, :too_large), do: "Provider response exceeds the byte cap. Content unavailable."

  defp problem(_, {:status, s}) when s in [406, 413, 422, 502, 503, 504],
    do: "Provider could not supply this content (HTTP #{s}, possibly a size limit)."

  defp problem(_, :binary), do: "Binary or non-UTF-8 content. Text unavailable."

  defp problem(ref, {:rate_limited, _} = reason) do
    Repos.problem(ref, reason) <>
      "\n" <> Jason.encode!(Switchboard.Tools.ReadResult.issue(:request, reason))
  end

  defp problem(ref, reason), do: Repos.problem(ref, reason)

  defp revision(scope, ref, path) do
    with {:ok, pr} <- get(scope, ref, path),
         %{"base" => %{"sha" => base}, "head" => %{"sha" => head}} <- pr,
         true <- sha?(base) and sha?(head),
         count = pr["changed_files"],
         true <- is_nil(count) or (is_integer(count) and count >= 0) do
      {:ok, %{base: base, head: head, changed_files: count}}
    else
      {:error, _} = error -> error
      _ -> {:error, "Provider did not identify both PR commits."}
    end
  end

  def sha?(sha),
    do: is_binary(sha) and Regex.match?(~r/\A(?:[0-9a-fA-F]{40}|[0-9a-fA-F]{64})\z/, sha)

  def get(scope, ref, path, params \\ [], format \\ :json) do
    case Repos.client(ref).review_get(scope, ref, path, params, format) do
      {:ok, %Req.Response{status: 200, body: body} = response} ->
        cond do
          Req.Response.get_header(response, "content-range") != [] or
              Req.Response.get_header(response, "x-truncated") == ["true"] ->
            {:error, :partial}

          (format == :list and is_list(body)) or (format == :page and is_map(body)) ->
            more =
              Enum.any?(
                Req.Response.get_header(response, "link"),
                &String.contains?(&1, ~s(rel="next"))
              )

            {:ok, {body, more}}

          format == :diff and is_binary(body) ->
            {:ok, body}

          format == :json and is_map(body) ->
            {:ok, body}

          true ->
            {:error, :unexpected_response}
        end

      {:ok, %Req.Response{status: s}} when s in 200..399 ->
        {:error, :partial}

      error ->
        Upstreams.body(error)
    end
  end

  def text?(bytes), do: String.valid?(bytes) and not String.contains?(bytes, <<0>>)
  def hash(bytes), do: :crypto.hash(:sha256, bytes)

  # JSON string encoding preserves indentation, trailing whitespace, newlines
  # and literal trust tags even though the outer wrapper trims its contents.
  def chunk(text, start) do
    remaining = binary_part(text, start, byte_size(text) - start)
    take_chunk(remaining, min(byte_size(remaining), 9_000))
  end

  defp take_chunk(text, size) do
    part = binary_part(text, 0, size)

    cond do
      not String.valid?(part) ->
        take_chunk(text, size - 1)

      byte_size(encode(part)) > 10_500 ->
        take_chunk(text, div(size, 2))

      size == byte_size(text) ->
        part

      true ->
        case List.last(:binary.matches(part, "\n")) do
          {n, _} -> binary_part(part, 0, n + 1)
          nil -> part
        end
    end
  end

  def encode(value), do: Jason.encode!(value, escape: :html_safe)

  def result(ref, binding, content, meta, next) do
    cursor = if next, do: Cursor.put(binding, next)

    {:ok,
     Untrusted.wrap(content, to_string(ref.host)) <>
       "\n" <> Jason.encode!(Map.put(meta, :cursor, cursor))}
  end
end
