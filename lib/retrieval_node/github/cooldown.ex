defmodule RetrievalNode.GitHub.Cooldown do
  @moduledoc """
  Until when no request may be sent to GitHub, because of a rate limit. Limits count
  per user or token, so they hold for every source. The wait is kept when the
  credential changes (the App's and `GITHUB_TOKEN` can be the same user's), and lost
  on a restart, which costs one request.

  When GitHub names no time, the wait is a minute, then twice as long each time (at
  most an hour) until a request succeeds, whichever jobs sent them.
  """
  use Agent

  @first 60
  @longest 3600

  def start_link(_opts), do: Agent.start_link(fn -> {now(), @first} end, name: __MODULE__)

  @doc """
  Holds all requests back for `seconds` (nil: GitHub named no time), unless they
  already are for longer.
  """
  @spec start(pos_integer() | nil) :: :ok
  def start(seconds) do
    Agent.update(__MODULE__, fn {until, next} ->
      # One more, as `now/0` leaves out the part of a second that has passed.
      until = max(until, now() + (seconds || next) + 1)
      {until, if(seconds, do: next, else: min(next * 2, @longest))}
    end)
  end

  @doc """
  A request succeeded: the next wait without a time is the first one again. Not
  during a wait: then the request was sent before the one that was refused.
  """
  @spec succeeded() :: :ok
  def succeeded do
    Agent.update(__MODULE__, fn {until, next} ->
      {until, if(until > now(), do: next, else: @first)}
    end)
  end

  @doc "The seconds left, 0 when requests may be sent."
  @spec left() :: non_neg_integer()
  def left, do: Agent.get(__MODULE__, fn {until, _next} -> max(until - now(), 0) end)

  @doc false
  def clear, do: Agent.update(__MODULE__, fn _state -> {now(), @first} end)

  defp now, do: System.monotonic_time(:second)
end
