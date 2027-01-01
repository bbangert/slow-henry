defmodule RetrievalNode.Ingest.ScrubberTest do
  # async: false — this module mutates global application env (`:gitleaks_cmd`)
  # and attaches telemetry handlers, which would race under concurrent tests.
  use RetrievalNode.DataCase, async: false

  alias RetrievalNode.Ingest.Scrubber
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.{SecretFinding, Source}

  @aws_key "AKIA1234567890ABCDEF"

  test "markdown around a key or its value doesn't hide the value" do
    for text <- [
          "**Password:** hunter2hunter2",
          "`api_key`: `hunter2hunter2`",
          "[token](https://x.dev): hunter2hunter2",
          "[**secret:**](https://x.dev) hunter2hunter2",
          "| password: | hunter2hunter2 |",
          "password:\n\n```sh\nhunter2hunter2\n```"
        ] do
      assert {:ok, %{redacted_content: redacted}} = Scrubber.scrub(text, :drive_folder)
      refute redacted =~ "hunter2", text
    end
  end

  test "no form of link or code fence hides a value from the scanner" do
    link_ends =
      ["(https://x.dev)", "(https://x.dev/a_(b))", "(https://x.dev/a_(b_(c)))", "()"] ++
        ["(https://x.dev/a\\)b)", "(<https://x.dev/a b>)", "(https://x.dev 'a title')"] ++
        ["(https://x.dev \"see :) here\")", "(https://x.dev (a title))", "[ref]", "[]", ""]

    links =
      for e <- link_ends,
          text <- ["[password]#{e}: V", "[password:]#{e} V", "password: [V]#{e}"],
          do: text

    infos = ["", "sh", "c#", "text/plain", "objective-c++", "js title=\"a b.js\"", "{.python .x}"]

    fences =
      for info <- infos,
          mark <- ["```", "````", "~~~"],
          prefix <- ["", "  ", "> ", "- ", "1. "] do
        "password:\n\n#{prefix}#{mark}#{info}\n#{prefix}V\n#{prefix}#{mark}"
      end

    for text <- links ++ fences do
      text = String.replace(text, "V", "hunter2hunter2")
      assert {:ok, %{redacted_content: redacted}} = Scrubber.scrub(text, :drive_folder)
      refute redacted =~ "hunter2", text
    end
  end

  # PCRE reports "no match" for the rest of the text when a match backtracks too far.
  test "long runs of markup after a key don't stop the scan" do
    for run <- [
          "\n```\n",
          "\n~~~\n",
          "\n```a b\n",
          "](a)",
          "][b]",
          "]",
          "\n- ",
          "\n1. ",
          "[ ] ",
          "`"
        ] do
      text = "token:" <> String.duplicate(run, 1_000) <> " x. password: hunter2hunter2"
      assert Enum.any?(Scrubber.regex_scan(text), &(&1.match =~ "hunter2hunter2")), run
    end
  end

  describe "regex_scan/1" do
    test "detects a planted AWS access key with byte offset + length" do
      content = "key = #{@aws_key}\n"
      assert [finding] = Scrubber.regex_scan(content)

      assert finding.secret_type == "aws_access_key_id"
      assert finding.detector == :regex_scanner
      assert finding.match == @aws_key
      assert binary_part(content, finding.start, finding.length) == @aws_key
    end

    test "detects a PEM private key block" do
      pem = "-----BEGIN RSA PRIVATE KEY-----\nMIIBOgIBAAExyz\n-----END RSA PRIVATE KEY-----"
      assert [%{secret_type: "private_key"}] = Scrubber.regex_scan(pem)
    end

    test "returns [] for content with no secrets" do
      assert Scrubber.regex_scan("just a normal sentence about databases") == []
    end

    test "detects EVERY occurrence of a repeated secret (no first-match collapse)" do
      content = "a #{@aws_key} b #{@aws_key} c"
      assert [f1, f2] = Scrubber.regex_scan(content)
      refute f1.start == f2.start
    end
  end

  describe "redact/2" do
    test "replaces the secret span in place and removes the plaintext (byte-correct)" do
      content = "aws = #{@aws_key} end"
      redacted = Scrubber.redact(content, Scrubber.regex_scan(content))

      refute String.contains?(redacted, @aws_key)
      assert redacted == "aws = [REDACTED:aws_access_key_id] end"
    end

    test "removes ALL copies of a repeated secret" do
      content = "#{@aws_key} and again #{@aws_key}"
      redacted = Scrubber.redact(content, Scrubber.regex_scan(content))
      refute String.contains?(redacted, @aws_key)
    end

    test "handles multiple distinct findings on one line without offset drift" do
      content = "a #{@aws_key} b ghp_ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 c"
      redacted = Scrubber.redact(content, Scrubber.regex_scan(content))

      refute String.contains?(redacted, @aws_key)
      refute String.contains?(redacted, "ghp_")
      assert String.starts_with?(redacted, "a ") and String.ends_with?(redacted, " c")
    end

    test "byte offsets stay correct after a multibyte UTF-8 character" do
      content = "€ prefix #{@aws_key} suffix"
      redacted = Scrubber.redact(content, Scrubber.regex_scan(content))

      refute String.contains?(redacted, @aws_key)
      assert String.starts_with?(redacted, "€ prefix [REDACTED:")
      assert String.valid?(redacted)
    end

    test "merges overlapping spans without corrupting the output" do
      content = "xx #{@aws_key} yy"

      overlapping = [
        %{start: 3, length: 20, secret_type: "aws_access_key_id"},
        %{start: 10, length: 13, secret_type: "generic_secret"}
      ]

      redacted = Scrubber.redact(content, overlapping)
      refute String.contains?(redacted, @aws_key)
      assert redacted == "xx [REDACTED:aws_access_key_id] yy"
    end
  end

  describe "redaction_left_secret?/2 (fail-closed post-condition)" do
    test "true when a high-confidence match still appears in the redacted content" do
      findings = [%{detector: :regex_scanner, secret_type: "aws_access_key_id", match: @aws_key}]
      assert Scrubber.redaction_left_secret?(findings, "leftover #{@aws_key}")
    end

    test "true for a surviving gitleaks-detected secret of any rule type" do
      findings = [%{detector: :gitleaks, secret_type: "custom-rule", match: "s3cr3t-token"}]
      assert Scrubber.redaction_left_secret?(findings, "s3cr3t-token still here")
    end

    test "false when the high-confidence secret is gone" do
      findings = [%{detector: :regex_scanner, secret_type: "aws_access_key_id", match: @aws_key}]
      refute Scrubber.redaction_left_secret?(findings, "all [REDACTED:aws_access_key_id] clean")
    end

    test "false for a surviving generic_secret (excluded from high-confidence)" do
      findings = [%{detector: :regex_scanner, secret_type: "generic_secret", match: "hunter2xx"}]
      refute Scrubber.redaction_left_secret?(findings, "still hunter2xx around")
    end
  end

  describe "scrub/2 policy" do
    setup do
      # Force the gitleaks path to fail deterministically (regardless of whether
      # gitleaks is installed on this machine) so the degrade path is exercised.
      prev = Application.get_env(:retrieval_node, :gitleaks_cmd)
      Application.put_env(:retrieval_node, :gitleaks_cmd, "no-such-gitleaks-binary-xyz")
      on_exit(fn -> Application.put_env(:retrieval_node, :gitleaks_cmd, prev) end)
      :ok
    end

    test "git source degrades to regex when gitleaks is unavailable, and still redacts" do
      {:ok, result} = Scrubber.scrub("token #{@aws_key}\n", :git_repo)

      assert result.scrub_mode == "gitleaks_degraded_regex"
      assert result.secrets_status == :redacted
      refute String.contains?(result.redacted_content, @aws_key)
    end

    test "git degrade emits the :scrub :degraded telemetry event" do
      handler = "scrub-degraded-#{inspect(self())}"
      on_exit(fn -> :telemetry.detach(handler) end)

      :telemetry.attach(
        handler,
        [:retrieval_node, :scrub, :degraded],
        fn _e, meas, _meta, pid -> send(pid, {:degraded, meas}) end,
        self()
      )

      Scrubber.scrub("hello", :git_repo)
      assert_receive {:degraded, %{count: 1}}
    end

    test "jira text is scanned by both, and by regex without gitleaks" do
      assert {:ok, %{scrub_mode: "gitleaks_degraded_regex", secrets_status: :clean}} =
               Scrubber.scrub("a normal jira comment", :jira_project)

      text = "password = #{@aws_key}, token glx_only-gitleaks"
      assert {:ok, %{redacted_content: degraded}} = Scrubber.scrub(text, :jira_project)
      refute degraded =~ @aws_key

      stub_gitleaks!("glx_only-gitleaks")

      assert {:ok, %{scrub_mode: "gitleaks+regex", redacted_content: redacted}} =
               Scrubber.scrub(text, :jira_project)

      refute redacted =~ @aws_key
      refute redacted =~ "glx_only"
    end

    # A gitleaks that reports `secret` where the text it scans holds it.
    defp stub_gitleaks!(secret) do
      path = Path.join(System.tmp_dir!(), "gitleaks-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm(path) end)

      File.write!(path, """
      #!/bin/sh
      grep -qF '#{secret}' "$4" || exit 0
      echo '[{"RuleID":"stub","Secret":"#{secret}"}]' > "$8"
      exit 1
      """)

      File.chmod!(path, 0o700)
      Application.put_env(:retrieval_node, :gitleaks_cmd, path)
    end

    test "drive text is redacted of what gitleaks finds and what the regexes find" do
      stub_gitleaks!("glx_only-gitleaks")
      # The second and third overlap.
      text = "a glx_only-gitleaks b #{@aws_key} c password: 12glx_only-gitleaks34 d"

      assert {:ok, result} = Scrubber.scrub(text, :drive_folder)
      assert result.scrub_mode == "gitleaks+regex"

      assert result.redacted_content ==
               "a [REDACTED:stub] b [REDACTED:aws_access_key_id] c [REDACTED:generic_secret] d"

      assert {:ok, %{scrub_mode: "gitleaks+regex", secrets_status: :clean}} =
               Scrubber.scrub("hello", :drive_folder)
    end

    test "drive text is scanned as it reads, without its markdown escapes" do
      token = "ghp_" <> String.duplicate("a1B2", 9)
      escaped = String.replace(token, "_", "\\_")

      for stub <- ["glx_only-gitleaks", "no-such-secret"] do
        stub_gitleaks!(stub)
        text = "é\\! 1\\. #{escaped} \\- glx\\_only\\-gitleaks\\. #{token}"
        assert {:ok, result} = Scrubber.scrub(text, :drive_folder)
        other = if stub =~ "glx", do: "[REDACTED:stub]", else: "glx\\_only\\-gitleaks"

        assert result.redacted_content ==
                 "é\\! 1\\. [REDACTED:github_token] \\- #{other}\\. [REDACTED:github_token]"

        # The audit log hashes the secret, not its escaped form.
        assert Enum.any?(result.findings, &(&1.match == token))
      end

      # One the scan missed (no word boundary) is no less a secret for its escapes.
      assert {:cancel, :unredactable_secret} =
               Scrubber.scrub("#{token} \\_#{escaped}\\_", :drive_folder)
    end

    test "an escape that sets a secret off from its surroundings doesn't hide it" do
      token = "ghp_" <> String.duplicate("a1B2", 9)

      for gitleaks <- [:stub, :missing],
          secret <- [@aws_key, token],
          {before, rest} <- [{"", "\\_"}, {"", "\\_x"}, {"x\\_ ", "\\_"}] do
        if gitleaks == :stub,
          do: stub_gitleaks!("no-such-secret"),
          else: Application.put_env(:retrieval_node, :gitleaks_cmd, "no-such-gitleaks")

        assert {:ok, result} = Scrubber.scrub(before <> secret <> rest, :drive_folder)
        refute result.redacted_content =~ secret
        assert String.ends_with?(result.redacted_content, rest)
      end

      stub_gitleaks!("glx-only")
      assert {:ok, result} = Scrubber.scrub("glx-only\\_ and glx\\-only", :drive_folder)
      assert result.redacted_content == "[REDACTED:stub]\\_ and [REDACTED:stub]"
      assert length(result.findings) == 2
    end

    test "every one of many escaped secrets is redacted in place" do
      # Quadratic in either number, this would take minutes.
      count = 20_000
      line = "\\- a\\_b #{@aws_key} c\\.\n"

      assert {:ok, result} = Scrubber.scrub(String.duplicate(line, count), :drive_folder)

      assert result.redacted_content ==
               String.duplicate("\\- a\\_b [REDACTED:aws_access_key_id] c\\.\n", count)
    end

    test "drive text degrades to the regexes, on prose secrets too" do
      prose = "The password: Summer2024! opens postgres://admin:hunter22pw@db.internal/prod"
      assert {:ok, result} = Scrubber.scrub(prose, :drive_folder)
      assert result.secrets_status == :redacted
      refute result.redacted_content =~ "Summer2024!"
      refute result.redacted_content =~ "hunter22pw"
    end

    test "no high-confidence secret survives in the redacted output" do
      {:ok, result} = Scrubber.scrub("k=#{@aws_key} db=postgres://u:p@h/d", :git_repo)
      refute Scrubber.redaction_left_secret?(result.findings, result.redacted_content)
    end

    test "content over the size cap is discarded (fail-closed), not scanned" do
      huge = String.duplicate("x", 5_000_001)
      assert {:cancel, :content_too_large} = Scrubber.scrub(huge, :jira_project)
    end
  end

  describe "record_findings/2 (audit log)" do
    test "writes SecretFinding rows with a sha256 hash — the raw secret is in NO column" do
      source = Repo.insert!(%Source{source_type: :git_repo, name: "r", identifier: "r"})
      findings = Scrubber.regex_scan("key #{@aws_key}")

      assert {:ok, 1} =
               Scrubber.record_findings(findings, %{
                 source_id: source.id,
                 file_reference: "lib/x.ex"
               })

      [row] = Repo.all(SecretFinding)
      assert row.match_hash == :crypto.hash(:sha256, @aws_key) |> Base.encode16(case: :lower)
      assert row.secret_type == "aws_access_key_id"
      assert row.action == :redacted

      # Whole-row check: the raw secret must not appear in any field's string form.
      row_dump = row |> Map.from_struct() |> Map.drop([:__meta__]) |> inspect()
      refute String.contains?(row_dump, @aws_key)
    end
  end

  describe "parse_gitleaks_report/2" do
    test "maps gitleaks JSON to findings and locates byte offsets in content" do
      content = "line one\nsecret is #{@aws_key} here\n"
      json = ~s([{"RuleID":"aws-access-key","Secret":"#{@aws_key}","StartLine":2}])

      assert [finding] = Scrubber.parse_gitleaks_report(json, content)
      assert finding.detector == :gitleaks
      assert binary_part(content, finding.start, finding.length) == @aws_key
    end

    test "emits a finding for EVERY occurrence of a duplicated secret" do
      content = "#{@aws_key} ... #{@aws_key}"
      json = ~s([{"RuleID":"aws","Secret":"#{@aws_key}"}])

      assert [a, b] = Scrubber.parse_gitleaks_report(json, content)
      refute a.start == b.start

      # gitleaks reports each occurrence, and each is still one finding.
      twice = ~s([{"RuleID":"aws","Secret":"#{@aws_key}","StartLine":1},
                  {"RuleID":"aws","Secret":"#{@aws_key}","StartLine":2}])
      assert Scrubber.parse_gitleaks_report(twice, content) == [a, b]
    end

    test "skips a reported secret whose text isn't found in content" do
      json = ~s([{"RuleID":"x","Secret":"NOTPRESENT"}])
      assert Scrubber.parse_gitleaks_report(json, "clean content") == []
    end
  end
end
