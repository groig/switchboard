defmodule Switchboard.Tools.RepoFile do
  @moduledoc "Resolve an exact commit tree and read the named Git blob. Never follow symlinks, refs or download URLs."
  use Switchboard.Tools.Support
  alias Switchboard.Repos
  alias Switchboard.Repos.Review

  @impl true
  def name, do: "repo_file"
  @impl true
  def title, do: "File at a commit"
  @impl true
  def description,
    do:
      "Read a UTF-8 file at an exact Forgejo or GitHub commit. Supply a full SHA from pr_diff. Lines are one-based. Decode and concatenate the untrusted JSON strings until cursor is null. Never follows branches, symlinks or external links."

  @impl true
  def input_schema,
    do: %{
      "type" => "object",
      "required" => ~w(repo commit path),
      "properties" => %{
        "repo" => %{"type" => "string", "description" => Repos.schema_description()},
        "commit" => %{"type" => "string", "description" => "Full immutable commit SHA."},
        "path" => %{"type" => "string", "description" => "Exact repository-relative file path."},
        "start_line" => %{"type" => "integer", "description" => "First line (default 1)."},
        "end_line" => %{
          "type" => "integer",
          "description" => "Last line inclusive (default EOF)."
        },
        "cursor" => Review.cursor_schema()
      }
    }

  @impl true
  def aliases,
    do: %{
      "repository" => "repo",
      "sha" => "commit",
      "ref" => "commit",
      "file" => "path",
      "from" => "start_line",
      "to" => "end_line"
    }

  @impl true
  def annotations, do: %{read_only: true, open_world: true}
  @impl true
  def connections, do: [:forgejo, :github]
  @impl true
  def sensitive_args, do: :all
  @impl true
  def example,
    do: %{
      args: %{
        "repo" => "demo/app",
        "commit" => String.duplicate("2", 40),
        "path" => "lib/example.ex",
        "start_line" => 2,
        "end_line" => 2
      },
      output: ~S"""
      <untrusted source="forgejo">
      "  def ready?, do: true\n"
      </untrusted>
      {"commit":"2222222222222222222222222222222222222222","first_line":2,"last_line":2,"cursor":null}
      """
    }

  @impl true
  def call(scope, args) do
    sha = String.downcase(args["commit"])
    parts = String.split(args["path"], "/")
    first = args["start_line"] || 1
    last = args["end_line"]

    cond do
      not Review.sha?(sha) ->
        {:error, "A full commit SHA is required."}

      Enum.any?(parts, &(&1 in ["", ".", ".."] or String.contains?(&1, ["\\", <<0>>]))) ->
        {:error, "Invalid repository-relative path."}

      first < 1 or (last != nil and last < first) ->
        {:error, "Invalid line range."}

      true ->
        Review.run(scope, __MODULE__, args, fn ref, binding, pos ->
          with {:ok, commit} <- Review.get(scope, ref, "/git/commits/" <> sha),
               %{"sha" => ^sha} <- commit,
               tree = get_in(commit, ["tree", "sha"]) || get_in(commit, ["commit", "tree", "sha"]),
               {:ok, blob} <- resolve(scope, ref, tree, parts),
               true <- (is_nil(pos) or pos.blob == blob) || {:error, :changed},
               {:ok, bytes} <- contents(scope, ref, blob) do
            render(ref, binding, pos, sha, blob, bytes, first, last)
          else
            {:error, _} = error -> error
            _ -> {:error, "The provider did not resolve the requested commit."}
          end
        end)
    end
  end

  defp resolve(scope, ref, tree, [part | rest]) do
    with true <- Review.sha?(tree),
         {:ok, %{"sha" => ^tree, "tree" => entries} = body} when is_list(entries) <-
           Review.get(scope, ref, "/git/trees/" <> tree) do
      case Enum.find(entries, &(&1["path"] == part)) do
        %{"type" => "tree", "sha" => child} when rest != [] ->
          resolve(scope, ref, child, rest)

        %{"type" => "blob", "sha" => blob, "mode" => mode}
        when rest == [] and mode in ["100644", "100755"] ->
          if Review.sha?(blob), do: {:ok, blob}, else: {:error, :unexpected_response}

        nil ->
          if body["truncated"] == true or
               (is_integer(body["total_count"]) and body["total_count"] > length(entries)),
             do: {:error, :partial},
             else: {:error, "No such path in the requested commit."}

        _ ->
          {:error, "The requested path is not a regular file."}
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :unexpected_response}
    end
  end

  defp contents(scope, ref, blob) do
    with {:ok, %{"sha" => ^blob, "size" => size, "content" => data, "encoding" => "base64"}}
         when is_binary(data) <- Review.get(scope, ref, "/git/blobs/" <> blob),
         {:ok, bytes} <- Base.decode64(data, ignore: :whitespace),
         true <- size == byte_size(bytes),
         algorithm = if(byte_size(blob) == 40, do: :sha, else: :sha256),
         true <-
           Base.encode16(:crypto.hash(algorithm, ["blob #{size}\0", bytes]), case: :lower) == blob,
         true <- Review.text?(bytes) || {:error, :binary} do
      {:ok, bytes}
    else
      {:error, _} = error -> error
      _ -> {:error, :partial}
    end
  end

  defp render(ref, binding, pos, sha, blob, bytes, first, last) do
    starts = [
      0 | for({n, _} <- :binary.matches(bytes, "\n"), n + 1 < byte_size(bytes), do: n + 1)
    ]

    total = if bytes == "", do: 0, else: length(starts)

    if first > max(total, 1) do
      {:error, "First line exceeds the file's #{total} lines."}
    else
      start = if pos, do: pos.offset, else: Enum.at(starts, first - 1)
      finish = if last && last < total, do: Enum.at(starts, last), else: byte_size(bytes)
      part = Review.chunk(binary_part(bytes, 0, finish), start)
      offset = start + byte_size(part)
      next = if offset < finish, do: %{offset: offset, blob: blob}

      meta = %{
        commit: sha,
        blob: blob,
        byte_offset: start,
        total_lines: total,
        first_line: if(total > 0, do: Enum.count(starts, &(&1 <= start))),
        last_line: if(total > 0, do: Enum.count(starts, &(&1 < offset)))
      }

      Review.result(ref, binding, Review.encode(part), meta, next)
    end
  end
end
