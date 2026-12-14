defmodule RetrievalNode.Memory.Scrub do
  @moduledoc """
  Every caller-supplied string that gets stored passes through here, by kind:
  `text/1` for free text, `json/1` for refs and meta, `identifier/1` for names
  and paths. Redaction can lengthen a value, so the size cap is re-checked after
  it. Anything that cannot be redacted safely is `:secret_rejected` (fail closed).
  """
  alias RetrievalNode.Ingest.Scrubber
  alias RetrievalNode.Memory.Limits

  @type error :: :secret_rejected | :too_large

  @doc "Redacts free text; the redacted result must still fit the text cap."
  @spec text(String.t() | nil) :: {:ok, String.t() | nil} | {:error, error()}
  def text(nil), do: {:ok, nil}

  def text(text) do
    with {:ok, redacted} <- redact(text) do
      if byte_size(redacted) > Limits.max_text_bytes(),
        do: {:error, :too_large},
        else: {:ok, redacted}
    end
  end

  @doc """
  Redacts every string value of a JSON value. A map key with a finding is
  rejected: keys cannot be redacted without colliding.
  """
  @spec json(term()) :: {:ok, term()} | {:error, error()}
  def json(value) do
    with {:ok, redacted} <- walk(value) do
      if byte_size(Jason.encode!(redacted)) > Limits.max_text_bytes(),
        do: {:error, :too_large},
        else: {:ok, redacted}
    end
  end

  @doc "A name or path: redacting it would break the reference, so any finding rejects it."
  @spec identifier(String.t() | nil) :: {:ok, String.t() | nil} | {:error, :secret_rejected}
  def identifier(nil), do: {:ok, nil}

  def identifier(value) do
    if Scrubber.regex_scan(value) == [], do: {:ok, value}, else: {:error, :secret_rejected}
  end

  defp redact(text) do
    findings = Scrubber.regex_scan(text)
    redacted = Scrubber.redact(text, findings)

    if Scrubber.redaction_left_secret?(findings, redacted),
      do: {:error, :secret_rejected},
      else: {:ok, redacted}
  end

  defp walk(value) when is_binary(value), do: redact(value)
  defp walk(value) when is_list(value), do: all_ok(value, &walk/1)

  defp walk(value) when is_map(value) do
    with {:ok, pairs} <- all_ok(Map.to_list(value), &walk_pair/1), do: {:ok, Map.new(pairs)}
  end

  defp walk(value), do: {:ok, value}

  defp walk_pair({key, value}) do
    with {:ok, key} <- walk_key(key), {:ok, value} <- walk(value), do: {:ok, {key, value}}
  end

  defp walk_key(key) when is_binary(key), do: identifier(key)
  defp walk_key(key), do: {:ok, key}

  defp all_ok(items, fun) do
    items
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end
end
