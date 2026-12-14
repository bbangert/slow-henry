defmodule RetrievalNode.Memory.Scrub do
  @moduledoc """
  Redacts secrets from free text before it is stored. The redacted text is what
  gets stored; if a high-confidence secret would survive redaction the write is
  refused (fail closed).
  """
  alias RetrievalNode.Ingest.Scrubber

  @spec text(String.t()) :: {:ok, String.t()} | {:error, :secret_rejected}
  def text(text) do
    findings = Scrubber.regex_scan(text)
    redacted = Scrubber.redact(text, findings)

    if Scrubber.redaction_left_secret?(findings, redacted),
      do: {:error, :secret_rejected},
      else: {:ok, redacted}
  end
end
