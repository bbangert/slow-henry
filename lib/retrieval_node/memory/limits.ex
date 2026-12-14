defmodule RetrievalNode.Memory.Limits do
  @moduledoc """
  Pure validation of memory tool arguments, per the Vagus memory contract.

  Arguments arrive as string-keyed maps. A missing required argument or a value
  of the wrong type is `{:invalid_argument, name}`; otherwise failures are
  `:invalid` or `:too_large`.
  """

  @max_name_chars 256
  @max_name_bytes 1024
  @max_text_bytes 65_536
  @max_refs 64
  @max_path_bytes 4096
  @default_k 8
  @max_k 100
  @max_bigint 9_223_372_036_854_775_807

  @type reason :: :invalid | :too_large | :reserved_kind | {:invalid_argument, String.t()}

  @doc "Maximum encoded size of a device's combined notes, in bytes."
  def max_text_bytes, do: @max_text_bytes

  @doc "A name field: non-empty, 256 chars and 1,024 bytes at most."
  @spec name(map(), String.t(), :required | :optional) ::
          {:ok, String.t() | nil} | {:error, reason()}
  def name(args, key, presence) do
    case fetch(args, key, presence) do
      :absent ->
        {:ok, nil}

      {:ok, value} when is_binary(value) ->
        non_empty(value, @max_name_bytes, @max_name_chars)

      {:ok, _} ->
        {:error, {:invalid_argument, key}}

      {:error, _} = error ->
        error
    end
  end

  @doc "A memory kind: a name that is not the reserved `tombstone`."
  def kind(args) do
    case name(args, "kind", :required) do
      {:ok, "tombstone"} -> {:error, :reserved_kind}
      other -> other
    end
  end

  @doc "A text field: at most 65,536 bytes; empty is accepted."
  @spec text(map(), String.t(), :required | :optional) ::
          {:ok, String.t() | nil} | {:error, reason()}
  def text(args, key, presence) do
    case fetch(args, key, presence) do
      :absent -> {:ok, nil}
      {:ok, value} when is_binary(value) -> text_value(value)
      {:ok, _} -> {:error, {:invalid_argument, key}}
      {:error, _} = error -> error
    end
  end

  @doc "recall's query: a text that is not blank."
  def query(args) do
    case text(args, "query", :required) do
      {:ok, value} -> if String.trim(value) == "", do: {:error, :invalid}, else: {:ok, value}
      error -> error
    end
  end

  @doc "At most 64 JSON-encodable items, encoding at most 65,536 bytes; default `[]`."
  def refs(args) do
    case Map.get(args, "refs") do
      nil ->
        {:ok, []}

      refs when is_list(refs) and length(refs) > @max_refs ->
        {:error, :too_large}

      refs when is_list(refs) ->
        encoded_within(refs)

      _ ->
        {:error, {:invalid_argument, "refs"}}
    end
  end

  @doc "A non-empty path of at most 4,096 bytes."
  def path(args) do
    case fetch(args, "path", :required) do
      {:ok, value} when is_binary(value) ->
        non_empty(value, @max_path_bytes, :infinity)

      {:ok, _} ->
        {:error, {:invalid_argument, "path"}}

      {:error, _} = error ->
        error
    end
  end

  @doc "A JSON object encoding to at most 65,536 bytes; default `%{}`."
  def meta(args) do
    case Map.get(args, "meta") do
      nil -> {:ok, %{}}
      meta when is_map(meta) -> encoded_within(meta)
      _ -> {:error, {:invalid_argument, "meta"}}
    end
  end

  @doc "recall's k: integer 1..100, default 8."
  def k(args) do
    case Map.get(args, "k") do
      nil -> {:ok, @default_k}
      k when is_integer(k) and k >= 1 and k <= @max_k -> {:ok, k}
      k when is_integer(k) -> {:error, :invalid}
      _ -> {:error, {:invalid_argument, "k"}}
    end
  end

  @doc "forget's arguments: ids in 1..bigint max; `replaced_by` is optional and differs from `id`."
  def forget_ids(args) do
    with {:ok, id} <- positive_int(args, "id", :required),
         {:ok, replaced_by} <- positive_int(args, "replaced_by", :optional) do
      if replaced_by == id, do: {:error, :invalid}, else: {:ok, id, replaced_by}
    end
  end

  defp positive_int(args, key, presence) do
    case fetch(args, key, presence) do
      :absent -> {:ok, nil}
      {:ok, n} when is_integer(n) and n > 0 and n <= @max_bigint -> {:ok, n}
      {:ok, n} when is_integer(n) -> {:error, :invalid}
      {:ok, _} -> {:error, {:invalid_argument, key}}
      {:error, _} = error -> error
    end
  end

  defp non_empty(value, max_bytes, max_chars) do
    with :ok <- clean(value) do
      cond do
        value == "" -> {:error, :invalid}
        max_chars != :infinity and String.length(value) > max_chars -> {:error, :too_large}
        byte_size(value) > max_bytes -> {:error, :too_large}
        true -> {:ok, value}
      end
    end
  end

  defp text_value(value) do
    with :ok <- clean(value) do
      if byte_size(value) > @max_text_bytes, do: {:error, :too_large}, else: {:ok, value}
    end
  end

  defp clean(value) do
    if String.valid?(value) and not String.contains?(value, <<0>>),
      do: :ok,
      else: {:error, :invalid}
  end

  # Postgres jsonb cannot store a NUL inside a string (Jason happily encodes it
  # as \\u0000 and the insert then fails), so a NUL anywhere in the value —
  # nested strings and object keys included — is invalid here, as it is for
  # the plain text fields.
  defp encoded_within(value) do
    case Jason.encode(value) do
      {:ok, json} when byte_size(json) > @max_text_bytes -> {:error, :too_large}
      {:ok, _} -> if nul_free?(value), do: {:ok, value}, else: {:error, :invalid}
      {:error, _} -> {:error, :invalid}
    end
  end

  defp nul_free?(value) when is_binary(value), do: not String.contains?(value, <<0>>)
  defp nul_free?(value) when is_list(value), do: Enum.all?(value, &nul_free?/1)

  defp nul_free?(value) when is_map(value),
    do: Enum.all?(value, fn {k, v} -> nul_free?(k) and nul_free?(v) end)

  defp nul_free?(_other), do: true

  defp fetch(args, key, presence) do
    case {Map.get(args, key), presence} do
      {nil, :required} -> {:error, {:invalid_argument, key}}
      {nil, :optional} -> :absent
      {value, _} -> {:ok, value}
    end
  end
end
