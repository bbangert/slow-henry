defmodule RetrievalNode.Embedding.Rejected do
  @moduledoc """
  Raised by an embedding backend that is up and serving but could not embed
  THIS input (for example an input the server refuses, or a response for it
  that is unusable while other inputs embed fine).

  The counterpart of `RetrievalNode.Embedding.Unavailable`: that one means
  "nobody can embed right now" and makes ingest pause; this one is a property
  of the input, so ingest counts it against the file like any other per-file
  failure. `:reason` carries the underlying term for logs and tests.
  """

  defexception [:message, :reason]

  @type t :: %__MODULE__{message: String.t(), reason: term()}

  @impl true
  def exception(opts) when is_list(opts) do
    reason = Keyword.fetch!(opts, :reason)
    what = Keyword.get(opts, :message, "embedding backend rejected the input")
    %__MODULE__{message: "#{what}: #{format(reason)}", reason: reason}
  end

  defp format(reason) when is_binary(reason), do: reason
  defp format(reason), do: inspect(reason)
end
