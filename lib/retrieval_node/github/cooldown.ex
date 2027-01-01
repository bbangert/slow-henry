defmodule RetrievalNode.GitHub.Cooldown do
  @moduledoc """
  Until when no request may be sent to GitHub, because of a rate limit. Limits count
  per token, so they hold for every source. Lost on a restart, which costs one
  request.
  """
  use Agent

  def start_link(_opts), do: Agent.start_link(fn -> now() end, name: __MODULE__)

  @doc "Holds all requests back for `seconds`, unless they already are for longer."
  @spec start(pos_integer()) :: :ok
  # One more, as `now/0` leaves out the part of a second that has passed.
  def start(seconds), do: Agent.update(__MODULE__, &max(&1, now() + seconds + 1))

  @doc "The seconds left, 0 when requests may be sent."
  @spec left() :: non_neg_integer()
  def left, do: Agent.get(__MODULE__, &max(&1 - now(), 0))

  @doc false
  def clear, do: Agent.update(__MODULE__, fn _until -> now() end)

  defp now, do: System.monotonic_time(:second)
end
