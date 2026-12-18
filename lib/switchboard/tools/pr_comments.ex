defmodule Switchboard.Tools.PrComments do
  @moduledoc "Inline discussion only. GitHub pages by PR, Forgejo by review."
  use Switchboard.Tools.Support
  alias Switchboard.Repos.Review

  @page_size 20
  @first %{page: 1, review: 0, comments_page: 1, seen: 0, review_id: nil, previous: nil}
  @impl true
  def name, do: "pr_comments"
  @impl true
  def title, do: "Inline pull request comments"
  @impl true
  def description,
    do:
      "Read inline review comments on Forgejo or GitHub. Excludes verdicts and top-level conversation. Follow cursor even on empty pages. JSON lines include native coordinates, thread references and outdated status when known. Null means unavailable. For fragment pages concatenate decoded strings until fragment_end, then parse the comment."

  @impl true
  def input_schema do
    put_in(Review.schema(), ["properties", "structured"], %{
      "type" => "boolean",
      "description" =>
        "Return structuredContent with comments or fragment_text. Default false keeps the JSON lines format."
    })
  end

  @impl true
  def aliases, do: Switchboard.Tools.PrStatus.aliases()
  @impl true
  def annotations, do: %{read_only: true, open_world: true}
  @impl true
  def connections, do: [:forgejo, :github]
  @impl true
  def sensitive_args, do: :all
  @impl true
  def example,
    do: %{
      args: %{"repo" => "demo/app", "number" => 7},
      output: ~S"""
      <untrusted source="github">
      {"id":9,"author":"reviewer","path":"lib/example.ex","side":"RIGHT","line":2,"body":"Check the empty case.","outdated":false}
      </untrusted>
      {"base":"1111111111111111111111111111111111111111","head":"2222222222222222222222222222222222222222","cursor":null}
      """
    }

  @impl true
  def call(scope, args) do
    Review.pull(scope, __MODULE__, args, fn ref, path, binding, revision, pos ->
      source = if pos, do: pos.source, else: @first

      with {:ok, rows, following} <- fetch(scope, ref, path, source),
           true <- Enum.all?(rows, &valid?/1) || {:error, :unexpected_response},
           normalized = Enum.map(rows, &normalize(ref.host, &1)),
           encoded = Enum.map(normalized, &Review.encode/1),
           hash = Review.hash(:erlang.term_to_binary(encoded)),
           true <- (is_nil(pos) or pos.hash in [nil, hash]) || {:error, :changed} do
        index = if pos, do: pos.index, else: 0
        offset = if pos, do: pos.offset, else: 0
        {body, meta, next_index, next_offset} = pack(Enum.drop(encoded, index), index, offset)

        next =
          cond do
            next_index < length(rows) -> position(revision, source, hash, next_index, next_offset)
            following -> position(revision, following, nil, 0, 0)
            true -> nil
          end

        if args["structured"] do
          data =
            if meta.fragment,
              do: %{fragment_text: Jason.decode!(body)},
              else: %{comments: Enum.slice(normalized, index, meta.count)}

          cursor = if next, do: Switchboard.Cursor.put(binding, next)
          data = Map.put(data, :repo, Switchboard.Repos.Ref.full(ref))

          Switchboard.Tools.ReadResult.result(
            ref.host,
            data,
            [],
            Map.merge(revision, Map.put(meta, :cursor, cursor))
          )
        else
          Review.result(ref, binding, body, Map.merge(revision, meta), next)
        end
      end
    end)
  end

  defp position(revision, source, hash, index, offset),
    do: %{revision: revision, source: source, hash: hash, index: index, offset: offset}

  defp fetch(scope, %{host: :github} = ref, path, source) do
    params = [page: source.page, per_page: @page_size, sort: "created", direction: "asc"]

    with {:ok, {rows, more}} <- Review.get(scope, ref, path <> "/comments", params, :list) do
      {:ok, rows, next_page(source.page, rows, more)}
    end
  end

  defp fetch(scope, %{host: :forgejo} = ref, path, source) do
    params = [page: source.page, limit: @page_size]

    with {:ok, {reviews, more}} <- Review.get(scope, ref, path <> "/reviews", params, :list) do
      candidates =
        reviews
        |> Enum.with_index()
        |> Enum.drop(source.review)
        |> Enum.reject(fn {review, _} -> review["comments_count"] == 0 end)

      following = next_page(source.page, reviews, more)

      case candidates do
        [] when not is_nil(source.review_id) ->
          {:error, :changed}

        [] ->
          {:ok, [], following}

        [{%{"id" => id} = review, i} | rest] when is_integer(id) and id > 0 ->
          params = [page: source.comments_page, limit: @page_size]

          with true <- source.review_id in [nil, id] || {:error, :changed},
               {:ok, {rows, more_comments}} <-
                 Review.get(scope, ref, path <> "/reviews/#{id}/comments", params, :list) do
            count = review["comments_count"]
            consumed = source.seen + length(rows)
            first_id = List.first(rows, %{})["id"]

            next =
              cond do
                more_comments or (is_integer(count) and count > consumed) ->
                  %{
                    source
                    | review: i,
                      review_id: id,
                      seen: consumed,
                      previous: first_id,
                      comments_page: source.comments_page + 1
                  }

                rest != [] ->
                  %{@first | page: source.page, review: i + 1}

                true ->
                  following
              end

            if (rows == [] and (more_comments or (is_integer(count) and count > consumed))) or
                 (first_id != nil and first_id == source.previous) do
              {:error, :partial}
            else
              {:ok, Enum.map(rows, &Map.put_new(&1, "pull_request_review_id", id)), next}
            end
          end

        _ ->
          {:error, :unexpected_response}
      end
    end
  end

  defp next_page(n, rows, more) do
    if more or length(rows) >= @page_size, do: %{@first | page: n + 1}
  end

  defp valid?(%{"id" => id, "path" => path, "body" => body}),
    do: is_integer(id) and is_binary(path) and is_binary(body)

  defp valid?(_), do: false

  defp normalize(host, c) do
    base =
      Map.take(
        c,
        ~w(id body path commit_id original_commit_id pull_request_review_id in_reply_to_id
      diff_hunk position original_position line original_line start_line original_start_line side start_side
      subject_type extra_lines_count created_at updated_at thread_id)
      )
      |> Map.put("author", get_in(c, ["user", "login"]) || get_in(c, ["user", "username"]))
      |> Map.put("resolved_by", get_in(c, ["resolver", "login"]))
      |> Map.put("outdated", outdated(host, c))

    case host do
      :forgejo ->
        Map.merge(base, %{
          "old_line" => positive(c["original_position"]),
          "new_line" => positive(c["position"])
        })

      :github ->
        base
    end
  end

  defp positive(n) when is_integer(n) and n > 0, do: n
  defp positive(_), do: nil
  defp outdated(_, %{"outdated" => flag}) when is_boolean(flag), do: flag
  defp outdated(:github, %{"subject_type" => "file"}), do: nil
  defp outdated(:github, %{"line" => nil, "original_line" => n}) when is_integer(n), do: true
  defp outdated(:github, %{"line" => n}) when is_integer(n), do: false
  defp outdated(_, _), do: nil

  defp pack([row | _], index, offset) when byte_size(row) > 10_000 or offset > 0 do
    part = Review.chunk(row, offset)
    stop = offset + byte_size(part)
    done = stop == byte_size(row)

    {Review.encode(part), %{fragment: true, fragment_end: done, byte_offset: offset},
     if(done, do: index + 1, else: index), if(done, do: 0, else: stop)}
  end

  defp pack(rows, index, 0) do
    {shown, _} =
      Enum.reduce_while(rows, {[], 0}, fn row, {acc, size} = state ->
        next = size + byte_size(row) + 1
        if next > 10_501, do: {:halt, state}, else: {:cont, {[row | acc], next}}
      end)

    {Enum.join(Enum.reverse(shown), "\n"), %{fragment: false, count: length(shown)},
     index + length(shown), 0}
  end
end
