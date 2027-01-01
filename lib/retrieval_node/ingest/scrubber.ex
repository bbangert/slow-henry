defmodule RetrievalNode.Ingest.Scrubber do
  @moduledoc """
  Secret detection + redaction, run as an in-process pre-step before content is
  chunked/embedded. **Fail-closed**: content is never embedded before it has
  passed at least the regex scanner (pure Elixir, no external dependency, cannot
  legitimately fail).

  Policy (`design-oban.md` §5.1):

    * **git** content → `gitleaks`. Exit 0 = clean; exit 1 = **secrets found**,
      which is *normal operation* — redact each finding in place (`[REDACTED:type]`),
      record an audit row, and PROCEED (a redacted chunk is still useful). Any other
      exit, or a missing/broken binary, is the *only* failure case: degrade to the
      regex scanner (a weaker but real scan) and emit a loud telemetry signal —
      never silently skip scanning.
    * **drive** text → `gitleaks` and the regex scanner, both. `gitleaks` knows
      many more token formats, but its rules are made for code: in prose it misses
      a plain password or a connection string, which the regexes find. Both scan
      the text as it is and without its markdown escapes: Drive exports `ghp_x`
      as `ghp\\_x`, which neither would recognise.
    * **GitHub** documents (`Ingest.GitHubDocs`: pull requests, issues, releases) → like Drive
      text: prose, in markdown.
    * **jira** text → the regex scanner directly.

  A high-confidence secret that survives redaction — or content that no scanner
  could run over at all — is discarded (`{:cancel, ...}`) rather than indexed —
  the "never index a plaintext secret" guarantee, enforced
  detector-agnostically via `redaction_left_secret?/2`. Audit rows store only a
  `sha256` of the match, never the raw secret. Secrets are also kept out of logs
  and telemetry: only exit codes / exception types are logged, never content or a
  tool's captured output.
  """

  require Logger

  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.SecretFinding

  @typedoc "A detected secret span: byte offset + length into the scanned content."
  @type finding :: %{
          detector: :gitleaks | :regex_scanner,
          rule_id: String.t(),
          secret_type: String.t(),
          start: non_neg_integer(),
          length: pos_integer(),
          match: String.t()
        }

  @type result :: %{
          redacted_content: String.t(),
          findings: [finding],
          scrub_mode: String.t(),
          secrets_status: :clean | :redacted
        }

  # Defensive upper bound on scan input. Exceeding it discards the content
  # (`{:cancel, ...}` = fail-closed, not indexed) rather than risk pathological
  # regex runtime. Upstream (2MB chunker cap, source clients) normally bounds this.
  @max_scan_bytes 5_000_000

  # Markdown that can stand between a key and its `:` (the end of emphasis, a code
  # span or a link), and between that and the value (the same, then a fence, a
  # quote, list or heading marker, a checkbox, a table cell). Without it,
  # `**Password:** x` or `[password](url): x` keeps its value.
  #
  # Any text matches these in one way only. PCRE gives up on a scan that backtracks
  # too much and reports no match, which would leave every later secret in place.

  # A link destination: no whitespace, parentheses balanced (three levels deep).
  @dest0 ~S"(?:[^()\s\\]|\\\S)*+"
  @dest1 ~S"(?:[^()\s\\]|\\\S|\(" <> @dest0 <> ~S"\))*+"
  @dest2 ~S"(?:[^()\s\\]|\\\S|\(" <> @dest1 <> ~S"\))*+"
  @dest3 ~S"(?:[^()\s\\]|\\\S|\(" <> @dest2 <> ~S"\))*+"
  @title ~S"""
         (?:"(?:[^"\\]|\\.)*+"|'(?:[^'\\]|\\.)*+'|\((?:[^()\\]|\\.)*+\))
         """
         |> String.trim()
  # How a link ends: `](url "title")`, `](<url>)`, `][ref]` or just `]`.
  @link_end ~S"\](?:\(\s*+(?:<[^<>\n]*+>|(?!<)" <>
              @dest3 <> ~S")(?:\s++" <> @title <> ~S")?+\s*+\)|\[[^\[\]]*+\])?+"
  # A fence's own line, whatever its info string, up to the newline that ends it.
  @fence ~S"\n(?:[ \t>*+-]|\d++[.)][ \t])*+(?:`{3,}+[^`\n]*+|~{3,}+[^\n]*+)(?=\n)"

  @after_key "(?:[*_`~]|" <> @link_end <> ")*"
  @gap "(?:" <>
         @link_end <>
         ~S"|\[[ xX]\]\s|\d+[.)]\s|(?!" <> @fence <> ~S")[\s*_`~>|\\#+-])*"
  # Capped, since an info string can hold a key that starts the same walk again.
  @before_value @gap <> "(?:" <> @fence <> @gap <> "){0,4}"

  # gitleaks-seeded, high-confidence patterns. {secret_type, rule_id, regex}.
  # Ordered high-confidence first; `generic_secret` is the noisy catch-all.
  @patterns [
    {"aws_access_key_id", "aws-access-key", ~r/\bAKIA[0-9A-Z]{16}\b/},
    {"gcp_api_key", "gcp-api-key", ~r/\bAIza[0-9A-Za-z\-_]{35}\b/},
    {"github_token", "github-pat", ~r/\bgh[pousr]_[0-9A-Za-z]{36,}\b/},
    {"slack_token", "slack-token", ~r/\bxox[baprs]-[0-9A-Za-z-]{10,}\b/},
    {"jwt", "jwt", ~r/\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\b/},
    {"private_key", "private-key",
     ~r/-----BEGIN (RSA|DSA|EC|PGP|OPENSSH) PRIVATE KEY-----[\s\S]+?-----END \1 PRIVATE KEY-----/},
    {"connection_string", "connection-string",
     ~r{(?:postgres(?:ql)?|mysql|mongodb(?:\+srv)?|redis|amqp)://[^\s:@/]+:[^\s@/]+@}},
    {"generic_secret", "generic-secret",
     ~r/(?i)(?:password|passwd|api[_-]?key|secret|token)#{@after_key}\s*[:=]#{@before_value}["']?([^\s"']{8,})["']?/}
  ]

  # Regex secret_types that must not survive redaction. The generic catch-all is
  # excluded (too noisy to hard-fail on). gitleaks findings are always treated as
  # high-confidence (they come from a real scanner).
  @high_confidence_types ~w(aws_access_key_id gcp_api_key github_token slack_token jwt private_key connection_string)

  @doc """
  Scrub `content` for the given `source_type`. Returns `{:ok, result}` (possibly
  with `secrets_status: :redacted`), or `{:cancel, reason}` — fail-closed — if a
  high-confidence secret survives redaction, the content is too large, or no scan
  could run at all (a `:scrub_unavailable` regex crash is deterministic, so it is
  discarded rather than retried).
  """
  @spec scrub(String.t(), atom()) :: {:ok, result} | {:cancel, atom()}
  def scrub(content, _source_type)
      when is_binary(content) and byte_size(content) > @max_scan_bytes do
    {:cancel, :content_too_large}
  end

  def scrub(content, :git_repo) when is_binary(content) do
    case gitleaks_or_degrade(content) do
      {:ok, findings} -> finish(content, findings, "gitleaks")
      :degraded -> regex_scrub(content, "gitleaks_degraded_regex")
    end
  end

  def scrub(content, type) when is_binary(content) and type in [:drive_folder, :github_doc] do
    case gitleaks_or_degrade(both_readings(content)) do
      {:ok, found} -> markdown_scrub(content, "gitleaks+regex", found)
      :degraded -> markdown_scrub(content, "gitleaks_degraded_regex", [])
    end
  end

  def scrub(content, :jira_project) when is_binary(content) do
    regex_scrub(content, "regex")
  end

  defp gitleaks_or_degrade(text) do
    with {:error, reason} <- gitleaks_scan(text) do
      # Log only the reason tag/exit code — never content or captured tool output.
      Logger.warning("gitleaks unavailable (#{inspect(reason)}); degrading to regex scan")
      :telemetry.execute([:retrieval_node, :scrub, :degraded], %{count: 1}, %{reason: reason})
      :degraded
    end
  end

  defp markdown_scrub(content, scrub_mode, found) do
    regex_scrub(content, scrub_mode, &markdown_findings(&1, found), &both_readings/1)
  end

  # `reading` of the redacted content is what is checked for surviving secrets.
  defp regex_scrub(
         content,
         scrub_mode,
         scan \\ &regex_scan/1,
         reading \\ &Function.identity/1
       ) do
    finish(content, scan.(content), scrub_mode, reading)
  rescue
    # The regex scanner is pure Elixir and should never raise; if it does, NOTHING
    # scanned this content — the true fail-closed terminal state. Log the exception
    # TYPE + stacktrace only (never the message, which could embed the content).
    # This is deterministic (same input re-raises), so we {:cancel} — discard the
    # content — rather than {:error}, which would burn Oban retries to no effect.
    e ->
      Logger.error(
        "regex scrub raised #{inspect(e.__struct__)}:\n" <>
          Exception.format_stacktrace(__STACKTRACE__)
      )

      {:cancel, :scrub_unavailable}
  end

  # Common tail: redact, then fail-closed verify that no high-confidence secret
  # survived, in `reading` of the redacted text, then build the result.
  defp finish(content, findings, scrub_mode, reading \\ &Function.identity/1) do
    redacted = redact(content, findings)

    if redaction_left_secret?(findings, reading.(redacted)) do
      {:cancel, :unredactable_secret}
    else
      {:ok,
       %{
         redacted_content: redacted,
         findings: findings,
         scrub_mode: scrub_mode,
         secrets_status: if(findings == [], do: :clean, else: :redacted)
       }}
    end
  end

  # CommonMark backslash escapes.
  @escape ~r/\\([!-\/:-@\[-`{-~])/

  defp unescape(markdown), do: Regex.replace(@escape, markdown, "\\1")

  # Neither alone is enough: an escape may split a token, or be what sets it off
  # from the text around it (`\_` after a key that must end at a word boundary).
  defp both_readings(markdown), do: markdown <> "\n" <> unescape(markdown)

  # The regexes' findings in either reading, and the places of the secrets
  # gitleaks `found` in both of them.
  defp markdown_findings(content, found) do
    text = unescape(content)
    secrets = Enum.uniq_by(found, &{&1.rule_id, &1.match})

    scan = fn reading ->
      Enum.flat_map(secrets, &occurrences(&1, reading)) ++ regex_scan(reading)
    end

    Enum.uniq_by(
      escaped_spans(scan.(text), content) ++ scan.(content),
      &{&1.detector, &1.secret_type, &1.start, &1.length}
    )
  end

  # Moves findings in `unescape(content)` to where they are in `content`. Their
  # `match` stays the secret itself, which is what the audit log hashes.
  defp escaped_spans(findings, content) do
    # Where each dropped backslash would be in the unescaped text, ascending.
    dropped =
      @escape
      |> Regex.scan(content, return: :index)
      |> Enum.with_index(fn [{at, _length} | _], index -> at - index end)
      |> List.to_tuple()

    original = fn at -> at + count_below(dropped, at, 0, tuple_size(dropped)) end

    for finding <- findings do
      start = original.(finding.start)
      %{finding | start: start, length: original.(finding.start + finding.length) - start}
    end
  end

  # How many elements of an ascending tuple are below `at`, by binary search.
  defp count_below(_sorted, _at, low, low), do: low

  defp count_below(sorted, at, low, high) do
    middle = div(low + high, 2)

    if elem(sorted, middle) < at,
      do: count_below(sorted, at, middle + 1, high),
      else: count_below(sorted, at, low, middle)
  end

  @doc "Scan `content` with the built-in regex patterns. Pure; no external deps."
  @spec regex_scan(String.t()) :: [finding]
  def regex_scan(content) when is_binary(content) do
    Enum.flat_map(@patterns, fn {type, rule_id, regex} ->
      regex
      # return: :index gives BYTE offsets; the first element is always the whole
      # match {start, len} (captures follow) — redact the whole match, not a capture.
      |> Regex.scan(content, return: :index)
      |> Enum.map(fn [{start, length} | _captures] ->
        %{
          detector: :regex_scanner,
          rule_id: rule_id,
          secret_type: type,
          start: start,
          length: length,
          match: binary_part(content, start, length)
        }
      end)
    end)
  end

  @doc """
  Replace every finding's span with `[REDACTED:type]`. Byte-correct (findings hold
  BYTE offsets, matching `Regex.scan(return: :index)`) and overlap-safe: spans are
  merged and applied in a single left-to-right reconstruction so offsets never drift.
  """
  @spec redact(String.t(), [finding]) :: String.t()
  def redact(content, []), do: content

  def redact(content, findings) do
    spans =
      findings
      |> Enum.map(&{&1.start, &1.start + &1.length, &1.secret_type})
      |> merge_spans()

    # Walk the merged spans left-to-right, accumulating [prefix, marker] iodata in
    # REVERSE (prepend is O(1)); reverse once at the end and flatten to a binary.
    {chunks, pos} =
      Enum.reduce(spans, {[], 0}, fn {s, e, type}, {acc, pos} ->
        prefix = binary_part(content, pos, s - pos)
        {[["[REDACTED:", type, "]"], prefix | acc], e}
      end)

    tail = binary_part(content, pos, byte_size(content) - pos)
    IO.iodata_to_binary(Enum.reverse([tail | chunks]))
  end

  # Sort spans ascending, merge any overlapping OR touching span (keeping the first
  # type), so the reconstruction in redact/2 never double-cuts a byte range.
  defp merge_spans(spans) do
    spans
    # Sort by position only (stable) so ties keep the first-encountered type —
    # findings arrive in @patterns order (high-confidence first), not alphabetical.
    |> Enum.sort_by(fn {s, e, _t} -> {s, e} end)
    |> Enum.reduce([], fn
      {s, e, _t}, [{ps, pe, pt} | rest] when s <= pe -> [{ps, max(pe, e), pt} | rest]
      span, acc -> [span | acc]
    end)
    |> Enum.reverse()
  end

  @doc """
  Fail-closed post-condition: `true` if any high-confidence finding's match text
  still appears in `redacted`. Detector-agnostic (checks the actual matched text,
  not just the built-in regexes), so a gitleaks-only secret type is covered too.
  Public so the guarantee is directly testable.
  """
  @spec redaction_left_secret?([finding], String.t()) :: boolean()
  def redaction_left_secret?(findings, redacted) do
    findings
    |> Enum.filter(&high_confidence?/1)
    |> Enum.uniq_by(& &1.match)
    |> Enum.any?(fn f -> String.contains?(redacted, f.match) end)
  end

  defp high_confidence?(%{detector: :gitleaks}), do: true
  defp high_confidence?(%{secret_type: type}), do: type in @high_confidence_types

  # Run gitleaks over `content`. Returns `{:ok, findings}` (empty on a clean exit 0,
  # populated on exit 1) or `{:error, reason}` when the binary is missing/broken or
  # exits unexpectedly (→ caller degrades to regex). Uses a temp file, not stdin
  # (`System.cmd` has no stdin option); the file lives in a private 0700 directory
  # with an unguessable name so its plaintext secrets aren't readable by other local
  # users. The binary is skipped (no temp file written) if it isn't on PATH.
  @spec gitleaks_scan(String.t()) :: {:ok, [finding]} | {:error, term()}
  defp gitleaks_scan(content) when is_binary(content) do
    case System.find_executable(gitleaks_cmd()) do
      nil -> {:error, :gitleaks_not_found}
      path -> run_gitleaks(path, content)
    end
  end

  # sobelow: `source`/`report`/`dir` are self-generated random names inside a
  # private 0700 temp dir this module creates (private_tmp_dir!/0), never
  # caller input; System.cmd is argument-list-only with a find_executable
  # guard on `path` — see reviews/p5-security.md.
  # sobelow_skip ["Traversal.FileModule", "CI.System"]
  defp run_gitleaks(path, content) do
    dir = private_tmp_dir!()
    source = Path.join(dir, "content")
    report = Path.join(dir, "report.json")

    try do
      File.write!(source, content)
      File.chmod!(source, 0o600)

      case System.cmd(
             path,
             [
               "detect",
               "--no-git",
               "--source",
               source,
               "--report-format",
               "json",
               "--report-path",
               report
             ],
             stderr_to_stdout: true
           ) do
        {_out, 0} -> {:ok, []}
        {_out, 1} -> {:ok, parse_gitleaks_report(File.read!(report), content)}
        # Drop the captured stderr — it can contain finding/secret text.
        {_out, code} -> {:error, {:gitleaks_exit, code}}
      end
    rescue
      # ErlangError/:enoent = binary broke mid-run; File.Error = temp I/O;
      # Jason.DecodeError = a malformed report. All degrade to regex rather than
      # crash scrub/2 (which would break the fail-closed degrade guarantee).
      e in [ErlangError, File.Error, Jason.DecodeError] ->
        {:error, {:gitleaks_unavailable, e.__struct__}}
    after
      File.rm_rf(dir)
    end
  end

  # A private (0700) temp directory with an unguessable name, created exclusively
  # (mkdir! fails if the path exists → no symlink pre-plant). The 0700 dir protects
  # the secret-bearing files inside regardless of their own mode.
  # sobelow: `dir` is a random unguessable name generated in this function
  # (never caller input); mkdir!/chmod! create it exclusively as 0700 — see
  # reviews/p5-security.md.
  # sobelow_skip ["Traversal.FileModule"]
  defp private_tmp_dir! do
    name = "rn-scrub-" <> Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
    dir = Path.join(System.tmp_dir!(), name)
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    dir
  end

  @doc """
  Parse a gitleaks JSON report into findings. Locates **every** occurrence of each
  reported secret in `content` (not just the first), so duplicated secrets are all
  redacted — otherwise copies 2..N would survive as plaintext.
  """
  @spec parse_gitleaks_report(String.t(), String.t()) :: [finding]
  def parse_gitleaks_report(json, content) do
    json
    |> Jason.decode!()
    # Every occurrence is located for each, so one entry per secret is enough.
    |> Enum.uniq_by(&{&1["RuleID"], &1["Secret"] || &1["Match"]})
    |> Enum.flat_map(&entry_to_findings(&1, content))
  end

  defp occurrences(%{match: secret} = finding, content) do
    for {start, length} <- :binary.matches(content, secret),
        do: Map.merge(finding, %{start: start, length: length})
  end

  defp entry_to_findings(entry, content) do
    secret = entry["Secret"] || entry["Match"] || ""
    rule_id = entry["RuleID"] || "gitleaks"

    if secret == "" do
      []
    else
      occurrences(
        %{detector: :gitleaks, rule_id: rule_id, secret_type: rule_id, match: secret},
        content
      )
    end
  end

  @doc """
  Persist an append-only `SecretFinding` audit row per finding, atomically (a bad
  changeset rolls the whole batch back rather than leaving a partial trail). Stores
  only a `sha256` of the matched text — never the raw secret. `attrs` needs
  `:source_id` and `:file_reference`; `:chunk_id` is optional.
  """
  @spec record_findings([finding], map()) ::
          {:ok, non_neg_integer()} | {:error, Ecto.Changeset.t()}
  def record_findings(findings, attrs) do
    now = DateTime.utc_now()

    Repo.transaction(fn ->
      Enum.reduce(findings, 0, &insert_finding(&1, attrs, now, &2))
    end)
  end

  defp insert_finding(finding, attrs, now, count) do
    case Repo.insert(finding_changeset(finding, attrs, now)) do
      {:ok, _row} -> count + 1
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  defp finding_changeset(finding, attrs, now) do
    SecretFinding.changeset(%SecretFinding{}, %{
      source_id: attrs.source_id,
      chunk_id: Map.get(attrs, :chunk_id),
      file_reference: attrs.file_reference,
      detector: finding.detector,
      rule_id: finding.rule_id,
      secret_type: finding.secret_type,
      span: %{"start" => finding.start, "length" => finding.length},
      match_hash: :crypto.hash(:sha256, finding.match) |> Base.encode16(case: :lower),
      action: :redacted,
      detected_at: now
    })
  end

  defp gitleaks_cmd, do: Application.get_env(:retrieval_node, :gitleaks_cmd) || "gitleaks"
end
