defmodule Switchboard.RocketChat.Quota do
  @moduledoc """
  Per-node observations of shared REST route windows. Only route constants, numbers
  and exhaustion markers enter this process. No request parameters or identities.
  """
  use GenServer
  alias Switchboard.{Controls, RateLimit, Tools, Upstreams}

  @listing ~w(subscriptions.get rooms.get)
  @routes %{
    "chat_unread" => @listing,
    "chat_channels" => ~w(subscriptions.get channels.list),
    "chat_inbox" => @listing ++ ~w(users.info chat.getMentionedMessages chat.getThreadMessages),
    "chat_read" =>
      ~w(rooms.info subscriptions.getOne im.messages channels.messages groups.messages channels.history groups.history im.history chat.getMessage chat.getThreadMessages),
    "chat_quota" => []
  }
  # A client backoff when the server supplies no usable deadline.
  @backoff 5_000

  def start_link(_), do: GenServer.start_link(__MODULE__, %{}, name: __MODULE__)
  @impl true
  def init(state), do: {:ok, state}

  defp now, do: System.system_time(:millisecond)
  defp utc(nil), do: nil
  defp utc(ms), do: DateTime.from_unix!(ms, :millisecond) |> DateTime.to_iso8601()
  defp budget, do: Upstreams.config(:rocketchat)[:route_budget] || 8

  def admit("/api/v1/" <> route = url) do
    if observation(route).blocked_until > now() do
      {:error, {:chat_quota, route}}
    else
      case RateLimit.take({:rocketchat_route, url}, budget()) do
        :ok -> :ok
        {:error, _} -> {:error, {:chat_quota, route}}
      end
    end
  end

  def record("/api/v1/" <> route, {:ok, %Req.Response{status: status} = resp} = result) do
    at = now()
    limit = number(resp, "x-ratelimit-limit")
    remaining = number(resp, "x-ratelimit-remaining")
    reset = number(resp, "x-ratelimit-reset")
    retry = retry_ms(resp)
    exhausted = status == 429 or remaining == 0

    if exhausted or Enum.any?([limit, remaining, reset, retry], &is_integer/1) do
      sample = %{
        at: at,
        limit: limit,
        remaining: remaining,
        reset: reset,
        retry: retry,
        exhausted: exhausted
      }

      GenServer.call(__MODULE__, {:record, route, sample})
    end

    if status == 429, do: {:error, {:chat_quota, route}}, else: result
  end

  def record(_, result), do: result

  defp number(resp, key) do
    with [s] when byte_size(s) <= 15 <- Req.Response.get_header(resp, key),
         true <- Regex.match?(~r/\A[0-9]+\z/, s),
         n when n <= 253_402_300_799_999 <- String.to_integer(s) do
      n
    else
      _ -> nil
    end
  end

  defp retry_ms(resp) do
    with [s] when byte_size(s) <= 40 <- Req.Response.get_header(resp, "retry-after"),
         ms when is_integer(ms) and ms >= 0 <- Req.Response.get_retry_after(resp),
         true <- now() + ms <= 253_402_300_799_999 do
      ms
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp observation(route), do: GenServer.call(__MODULE__, {:get, route})

  @empty %{
    at: nil,
    limit: nil,
    remaining: nil,
    reset: nil,
    retry: nil,
    blocked_until: 0,
    fallback: false
  }
  @impl true
  def handle_call({:get, route}, _, state), do: {:reply, Map.get(state, route, @empty), state}

  def handle_call({:record, route, sample}, _, state) do
    old = Map.get(state, route, @empty)
    # Late concurrent successes cannot shorten a refusal.
    deadline = max(sample.reset || old.reset || 0, sample.at + (sample.retry || 0))
    fallback = sample.exhausted and deadline <= sample.at

    until =
      cond do
        fallback -> max(old.reset || 0, sample.at + @backoff)
        sample.exhausted -> deadline
        true -> 0
      end

    entry =
      if old.blocked_until > max(until, sample.at) do
        old
      else
        Map.merge(sample, %{blocked_until: until, fallback: fallback})
      end

    {:reply, :ok, Map.put(state, route, entry)}
  end

  def snapshot(scope) do
    tools =
      for {name, routes} <- @routes do
        {:ok, mod} = Tools.fetch(name)
        Map.merge(tool(scope, mod), %{enabled: Controls.tool_enabled?(name), routes: routes})
      end

    routes = @routes |> Map.values() |> List.flatten() |> Enum.uniq() |> Enum.sort()
    %{tools: tools, routes: Enum.flat_map(routes, &layers/1)}
  end

  defp tool(scope, mod) do
    local({scope.user.id, mod.name()}, Controls.rate_limit(mod))
    |> Map.merge(%{layer: "tool", tool: mod.name(), scope: "person/tool/node"})
  end

  defp local(key, capacity) do
    at = now()
    {remaining, wait, full} = RateLimit.peek(key, capacity)

    %{
      limit: capacity,
      window_ms: 60_000,
      unit: "requests",
      refill: "continuous",
      remaining: remaining,
      observed_at: utc(at),
      reset_at: nil,
      full_at: utc(at + full),
      retry_after_ms: nil,
      next_retry_at: utc(at + wait),
      wait_ms: wait
    }
  end

  defp layers(route) do
    local = local({:rocketchat_route, "/api/v1/" <> route}, budget())
    obs = observation(route)
    at = now()
    wait = max(0, obs.blocked_until - at)

    status =
      cond do
        is_nil(obs.at) ->
          "unknown"

        (is_integer(obs.reset) and obs.reset <= at) or
            (is_nil(obs.reset) and obs.blocked_until > 0 and wait == 0) ->
          "stale"

        is_nil(obs.reset) or is_nil(obs.limit) or is_nil(obs.remaining) ->
          "partial"

        true ->
          "observed"
      end

    [
      Map.merge(local, %{layer: "adapter", route: route, scope: "route/node"}),
      %{
        layer: "upstream",
        route: route,
        scope: "GET/route/client-IP",
        refill: "fixed",
        status: status,
        unit: "requests",
        window_ms: nil,
        limit: obs.limit,
        remaining: obs.remaining,
        observed_at: utc(obs.at),
        reset_at: utc(obs.reset),
        retry_after_ms: obs.retry,
        fallback_backoff: obs.fallback,
        wait_ms: wait,
        next_retry_at: if(wait > 0, do: utc(obs.blocked_until))
      }
    ]
  end

  def retry(scope, mod, route \\ nil) do
    layers = [tool(scope, mod) | if(route, do: layers(route), else: [])]
    wait = Enum.max(Enum.map(layers, & &1.wait_ms))

    %{
      error: "rate_limited",
      resume: "repeat_request",
      tool: mod.name(),
      route: route,
      wait_ms: wait,
      next_retry_at: utc(now() + wait),
      layers: layers
    }
  end
end
