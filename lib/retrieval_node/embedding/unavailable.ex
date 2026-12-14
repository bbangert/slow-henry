defmodule RetrievalNode.Embedding.Unavailable do
  @moduledoc """
  Raised by an embedding backend that talks to an external service when that
  service cannot produce usable vectors: transport failure, non-200 response,
  malformed body, wrong vector count, or a vector shorter than the target
  dimensionality.

  There is deliberately no fallback to another backend — a caller that cannot
  embed must fail visibly rather than store or search with different vectors.
  `:reason` carries the underlying term for logs and tests.
  """

  defexception [:message, :reason]

  @type t :: %__MODULE__{message: String.t(), reason: term()}

  @impl true
  def exception(opts) when is_list(opts) do
    reason = Keyword.fetch!(opts, :reason)
    what = Keyword.get(opts, :message, "embedding backend unavailable")
    %__MODULE__{message: "#{what}: #{format(reason)}", reason: reason}
  end

  defp format(reason) when is_binary(reason), do: reason
  defp format(%{__exception__: true} = e), do: Exception.message(e)
  defp format(reason), do: inspect(reason)
end
