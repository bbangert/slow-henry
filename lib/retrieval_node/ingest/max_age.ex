defmodule RetrievalNode.Ingest.MaxAge do
  @moduledoc """
  The `max_age` of what is indexed from GitHub beside a repository's code
  (`max_age = "2y"` in sources.toml): a number from 1 to 999 and `d`, `w`, `m` or
  `y`, for days, weeks, months or years.
  """

  @format ~r/\A([1-9][0-9]{0,2})([dwmy])\z/
  @units %{"d" => :day, "w" => :week, "m" => :month, "y" => :year}

  @doc "Whether `value` is a valid `max_age`."
  @spec valid?(term()) :: boolean()
  def valid?(value), do: is_binary(value) and value =~ @format

  @doc """
  The time before which something is too old under a source's `config`: a midnight in
  UTC, as GitHub writes times, so that the two compare as text. Without a `max_age` it
  is "", which is before all of them.
  """
  @spec cutoff(map(), Date.t()) :: String.t()
  def cutoff(config, today \\ Date.utc_today())

  def cutoff(%{"max_age" => value}, today) do
    [_, number, unit] = Regex.run(@format, value)
    "#{Date.shift(today, [{@units[unit], -String.to_integer(number)}])}T00:00:00Z"
  end

  def cutoff(_config, _today), do: ""
end
