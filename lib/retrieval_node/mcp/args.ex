defmodule RetrievalNode.MCP.Args do
  @moduledoc """
  Checks of the text arguments of MCP tools, which the callers of an
  unauthenticated endpoint choose. Each returns `:ok` or `{:error, message}`, the
  message being the tool's answer.
  """

  # Covers any name, id or login. pg_trgm/word_similarity cost scales with the
  # length of the input, and Postgres refuses a NUL.
  @max_bytes 256

  @doc "Whether `value` is a text that can be looked for."
  @spec text(atom(), term()) :: :ok | {:error, String.t()}
  def text(name, value) when is_binary(value) do
    cond do
      not String.valid?(value) or String.contains?(value, <<0>>) ->
        {:error, "invalid #{name}"}

      String.trim(value) == "" ->
        {:error, "#{name} must not be blank"}

      byte_size(value) > @max_bytes ->
        {:error, "#{name} too long (#{byte_size(value)} bytes, max #{@max_bytes})"}

      true ->
        :ok
    end
  end

  def text(name, _value), do: {:error, "#{name} must be a string"}

  @doc "Like `text/2`, for an argument that may be left out."
  @spec optional_text(atom(), term()) :: :ok | {:error, String.t()}
  def optional_text(_name, nil), do: :ok
  def optional_text(name, value), do: text(name, value)
end
