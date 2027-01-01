defmodule RetrievalNode.Ingest.Workers.JiraSyncTest do
  # async: false — `:jira_req_options` is application env.
  use RetrievalNode.DataCase, async: false
  use Oban.Testing, repo: RetrievalNode.Repo

  import ExUnit.CaptureLog

  alias RetrievalNode.Chunking.MarkdownImpl
  alias RetrievalNode.Ingest.Jira
  alias RetrievalNode.Ingest.Workers.JiraSync
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.{PendingChunk, Source, SyncState}

  @max_pages 50

  setup do
    prev = Application.fetch_env(:retrieval_node, :jira_req_options)
    Application.put_env(:retrieval_node, :jira_req_options, plug: {Req.Test, __MODULE__})

    on_exit(fn ->
      case prev do
        {:ok, options} -> Application.put_env(:retrieval_node, :jira_req_options, options)
        :error -> Application.delete_env(:retrieval_node, :jira_req_options)
      end
    end)
  end

  defp source!(config \\ %{}) do
    Repo.insert!(%Source{
      source_type: :jira_project,
      name: "Jira: ENG",
      identifier: "ENG",
      config: config
    })
  end

  defp issue(key, resolved \\ "2026-03-01T10:00:00.000+0000", fields \\ %{}) do
    %{
      "key" => key,
      "fields" => Map.merge(%{"summary" => "S #{key}", "resolutiondate" => resolved}, fields)
    }
  end

  defp page(issues, nil), do: {200, %{"issues" => issues, "isLast" => true}}
  defp page(issues, next), do: {200, %{"issues" => issues, "nextPageToken" => next}}

  # `responder` gets each request's query params and returns {status, body};
  # the params are also sent to the test.
  defp stub(responder) do
    test = self()

    Req.Test.stub(__MODULE__, fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)
      send(test, {:request, conn.request_path, conn.query_params})

      case responder.(conn.query_params) do
        {429, _} ->
          conn |> Plug.Conn.put_resp_header("retry-after", "30") |> Plug.Conn.send_resp(429, "")

        {status, body} ->
          conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
      end
    end)
  end

  # The query params of every request made so far.
  defp requests(acc \\ []) do
    receive do
      {:request, "/rest/api/3/search/jql", params} -> requests([params | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp run(source), do: perform_job(JiraSync, %{"source_id" => source.id})

  defp cursor(source), do: Repo.get_by!(SyncState, source_id: source.id).cursor

  # Of the connected account, unless it says otherwise.
  defp cursor!(source, cursor) do
    id = "https://jira.test\0test@example.com\0https://jira.test"
    account = :sha256 |> :crypto.hash(id) |> Base.encode16()
    cursor = Map.merge(%{"account" => binary_part(account, 0, 16)}, cursor)
    Repo.insert!(%SyncState{source_id: source.id, cursor: cursor})
  end

  defp staged_keys,
    do: PendingChunk |> Repo.all() |> Enum.map(& &1.natural_key) |> Enum.sort()

  test "asks the enhanced search for markdown-renderable fields, a page at a time" do
    source = source!()

    stub(fn
      %{"nextPageToken" => "t1"} -> page([issue("ENG-2", "2026-04-01T10:00:00.000+0000")], nil)
      _ -> page([issue("ENG-1")], "t1")
    end)

    assert :ok = run(source)

    assert [first, second] = requests()
    refute Map.has_key?(first, "nextPageToken")
    assert first["jql"] =~ ~s|project = "ENG" AND statusCategory = Done ORDER BY|
    assert first["maxResults"] == "100"
    assert first["fields"] == "summary,description,resolutiondate,issuetype,status,resolution"
    assert second["nextPageToken"] == "t1"
    assert second["jql"] == first["jql"]

    assert staged_keys() == ["jira:ENG-1", "jira:ENG-2"]

    assert Map.delete(cursor(source), "account") == %{
             "fields" => [],
             "resolutiondate_watermark" => "2026-04-01T10:00:00.000+0000"
           }

    stub(fn _ -> page([], nil) end)
    assert :ok = run(source)
    assert [%{"jql" => jql}] = requests()
    assert jql =~ ~s|resolutiondate >= "2026-03-31"|
  end

  test "a run stops at the page cap; the next continues the same search from there" do
    source = source!()
    cursor!(source, %{"resolutiondate_watermark" => "2026-01-10T00:00:00.000+0000"})

    # Every page is resolved on one day, so the watermark alone could never get
    # past the cap.
    stub(fn params ->
      n = String.to_integer(params["nextPageToken"] || "0")
      page([issue("ENG-#{n}")], if(n < @max_pages + 1, do: "#{n + 1}"))
    end)

    assert :ok = run(source)
    first_run = requests()
    assert length(first_run) == @max_pages

    assert Map.delete(cursor(source), "account") == %{
             "resolutiondate_watermark" => "2026-03-01T10:00:00.000+0000",
             "resume" => %{
               "since" => "2026-01-10T00:00:00.000+0000",
               "page_token" => "#{@max_pages}"
             }
           }

    assert :ok = run(source)
    assert [resumed, last] = requests()
    assert resumed["nextPageToken"] == "#{@max_pages}"
    assert resumed["jql"] == hd(first_run)["jql"]
    assert last["nextPageToken"] == "#{@max_pages + 1}"

    assert length(staged_keys()) == @max_pages + 2
    refute Map.has_key?(cursor(source), "resume")
  end

  test "a 429 on a later page keeps what was staged and snoozes; the retry continues" do
    source = source!()

    stub(fn
      %{"nextPageToken" => "t1"} -> {429, nil}
      _ -> page([issue("ENG-1")], "t1")
    end)

    assert {:snooze, 30} = run(source)
    assert staged_keys() == ["jira:ENG-1"]
    assert cursor(source)["resume"] == %{"since" => nil, "page_token" => "t1"}
    requests()

    stub(fn _ -> page([issue("ENG-2")], nil) end)
    assert :ok = run(source)
    assert [%{"nextPageToken" => "t1"}] = requests()
    assert staged_keys() == ["jira:ENG-1", "jira:ENG-2"]
  end

  for {status, kept?} <- [{400, false}, {410, false}, {401, true}, {403, true}, {503, true}] do
    test "a #{status} on a resumed page #{if kept?, do: "keeps", else: "drops"} the token" do
      source = source!()
      resume = %{"since" => "2026-02-01T00:00:00.000+0000", "page_token" => "old"}
      watermark = "2026-03-01T10:00:00.000+0000"
      cursor!(source, %{"resolutiondate_watermark" => watermark, "resume" => resume})
      stub(fn _ -> {unquote(status), %{"errorMessages" => ["no"]}} end)

      assert {:error, {:jira_http, unquote(status), _}} = run(source)
      dropped = %{resume | "page_token" => nil}
      assert cursor(source)["resume"] == if(unquote(kept?), do: resume, else: dropped)
      assert cursor(source)["resolutiondate_watermark"] == watermark
    end
  end

  test "a token refused mid-backfill restarts the backfill, not from the watermark" do
    source = source!()

    stub(fn
      %{"nextPageToken" => "t1"} -> {400, %{}}
      _ -> page([issue("ENG-1")], "t1")
    end)

    assert {:error, _} = run(source)
    requests()

    stub(fn _ -> page([issue("ENG-1"), issue("ENG-2", nil)], nil) end)
    assert :ok = run(source)
    assert [retry] = requests()
    refute Map.has_key?(retry, "nextPageToken")
    refute retry["jql"] =~ "resolutiondate >="
    assert staged_keys() == ["jira:ENG-1", "jira:ENG-1", "jira:ENG-2"]
  end

  test "the watermark never goes backwards, and isLast wins over a token" do
    source = source!()
    watermark = "2026-05-01T00:00:00.000+0000"
    cursor!(source, %{"resolutiondate_watermark" => watermark})

    stub(fn _ ->
      {200, %{"issues" => [issue("ENG-1")], "isLast" => true, "nextPageToken" => "t1"}}
    end)

    assert :ok = run(source)
    assert length(requests()) == 1
    assert Map.delete(cursor(source), "account") == %{"resolutiondate_watermark" => watermark}
  end

  test "a token handed back unchanged is an error that restarts the pass" do
    source = source!()
    stub(fn _ -> page([issue("ENG-1")], "same") end)

    assert {:error, :repeated_page_token} = run(source)
    assert length(requests()) == 2
    # Not over: issues without a resolution date may still be unread.
    assert cursor(source)["resume"] == %{"since" => nil, "page_token" => nil}
  end

  test "a rendered issue is chunked by its headings, under its key and summary" do
    source = source!()
    text = &%{"type" => "text", "text" => &1}
    heading = &%{"type" => "heading", "attrs" => %{"level" => 1}, "content" => [text.(&1)]}
    body = %{"type" => "paragraph", "content" => [text.(String.duplicate("word ", 120))]}
    code = %{"type" => "codeBlock", "content" => [text.("# a comment\n\nrun")]}
    content = [heading.("Cause"), body, code, heading.("Fix"), body]
    fields = %{"description" => %{"type" => "doc", "content" => content}}

    stub(fn _ -> page([issue("ENG-1", nil, fields)], nil) end)
    assert :ok = run(source)
    assert [row] = Repo.all(PendingChunk)
    assert {:ok, chunks} = MarkdownImpl.chunk(row.raw_content, row.lang)

    assert Enum.map(chunks, & &1.breadcrumb) == ["ENG-1: S ENG-1", "ENG-1: S ENG-1 > Fix"]
  end

  describe "fetch_keys/2" do
    defp keys(%{"jql" => jql}), do: ~r/"(.+?)"/ |> Regex.scan(jql) |> Enum.map(&List.last/1)

    test "reads every page of the enhanced search" do
      stub(fn
        %{"nextPageToken" => "t1"} -> page([issue("ENG-2")], nil)
        _ -> page([issue("ENG-1")], "t1")
      end)

      assert {:ok, [%{key: "ENG-1"}, %{key: "ENG-2"}]} = Jira.fetch_keys(["ENG-1", "ENG-2"])
      assert [_, _] = requests()
    end

    test "gives up on tokens that never end" do
      stub(fn params -> page([issue("ENG-1")], "#{params["nextPageToken"]}x") end)
      assert {:error, :too_many_pages} = Jira.fetch_keys(["ENG-1", "ENG-2"])
      assert [_, _] = requests()
    end

    test "a key Jira refuses is left out, the others kept" do
      stub(fn params ->
        if "ENG-3" in keys(params),
          do: {400, %{"errorMessages" => ["no such issue"]}},
          else: page(Enum.map(keys(params), &issue/1), nil)
      end)

      all = for n <- 1..5, do: "ENG-#{n}"
      assert {:ok, issues} = Jira.fetch_keys(all)
      assert Enum.map(issues, & &1.key) == all -- ["ENG-3"]
    end
  end

  # Atlassian is removing the search endpoint without `/jql` (CHANGE-2046).
  test "no code names the removed search endpoint" do
    for path <- Path.wildcard("lib/**/*.ex") do
      refute File.read!(path) =~ ~r{rest/api/\w+/search(?!/jql)}, path
    end
  end

  test "a 200 that is not a search result is an error, not an empty project" do
    source = source!()
    stub(fn _ -> {200, %{"message" => "login"}} end)

    assert {:error, {:jira_http, 200, _}} = run(source)
    assert is_nil(Repo.get_by!(SyncState, source_id: source.id).last_synced_at)
  end

  test "stages markdown with the fields the project turned on, and only those" do
    source = source!(%{"assignee" => true, "parent" => true})

    fields = %{
      "issuetype" => %{"name" => "Story"},
      "status" => %{"name" => "Done"},
      "resolution" => %{"name" => "Fixed"},
      "assignee" => %{"displayName" => "Ada"},
      "reporter" => %{"displayName" => "Grace"},
      "parent" => %{
        "key" => "ENG-0",
        "fields" => %{"summary" => "Big thing", "issuetype" => %{"name" => "Epic"}}
      },
      "description" => %{
        "type" => "doc",
        "content" => [
          %{
            "type" => "heading",
            "attrs" => %{"level" => 1},
            "content" => [%{"type" => "text", "text" => "Cause"}]
          }
        ]
      }
    }

    stub(fn _ -> page([issue("ENG-1", "2026-03-01T10:00:00.000+0000", fields)], nil) end)
    assert :ok = run(source)
    assert [%{"fields" => requested}] = requests()
    assert String.ends_with?(requested, ",resolution,assignee,parent")

    assert [row] = Repo.all(PendingChunk)
    assert row.lang == "markdown"

    assert row.raw_content == """
           # ENG-1: S ENG-1
           Type: Story · Status: Done, Fixed · Resolved: 2026-03-01
           Assignee: Ada
           Parent: ENG-0 (Epic): Big thing

           ## Cause\
           """

    assert row.metadata == %{
             "issue_key" => "ENG-1",
             "url" => "https://jira.test/browse/ENG-1",
             "resolutiondate" => "2026-03-01T10:00:00.000+0000",
             "issue_type" => "Story",
             "status" => "Done",
             "resolution" => "Fixed",
             "assignee" => "Ada",
             "parent" => "ENG-0",
             "parent_type" => "Epic"
           }

    assert cursor(source)["fields"] == ["assignee", "parent"]
  end

  # The rule: only the text is scrubbed, so no summary may reach metadata.
  test "no summary reaches chunk metadata, which is not scrubbed" do
    source = source!(%{"parent" => true})
    secret = "token=hunter2hunter2"
    parent = %{"key" => "ENG-0", "fields" => %{"summary" => "epic #{secret}"}}
    fields = %{"summary" => "leak #{secret}", "parent" => parent}

    stub(fn _ -> page([issue("ENG-1", nil, fields)], nil) end)
    assert :ok = run(source)

    assert [row] = Repo.all(PendingChunk)
    assert row.raw_content =~ "Parent: ENG-0: epic #{secret}"
    refute inspect(row.metadata) =~ "hunter2"
  end

  test "an unset person or parent adds no line and no metadata" do
    source = source!(%{"assignee" => true, "reporter" => true, "parent" => true})
    unset = %{"assignee" => nil, "reporter" => %{"displayName" => "Grace"}}

    stub(fn _ -> page([issue("ENG-1", nil, unset)], nil) end)
    assert :ok = run(source)

    assert [row] = Repo.all(PendingChunk)
    assert row.raw_content == "# ENG-1: S ENG-1\nReporter: Grace"
    assert row.metadata["reporter"] == "Grace"
    assert Map.keys(row.metadata) == ["issue_key", "reporter", "url"]
  end

  test "a sync with unchanged fields is incremental; turning them off refetches" do
    source = source!(%{"reporter" => true})
    stub(fn _ -> page([issue("ENG-1")], nil) end)

    assert :ok = run(source)
    assert :ok = run(source)
    assert [_, %{"jql" => second}] = requests()
    assert second =~ "resolutiondate >="

    source |> Source.update_changeset(%{config: %{}}) |> Repo.update!()
    assert :ok = run(source)
    assert [%{"jql" => third}] = requests()
    refute third =~ "resolutiondate >="
    assert cursor(source)["fields"] == []
  end

  test "changing the optional fields fetches every issue again" do
    source = source!(%{"reporter" => true})

    cursor!(source, %{
      "resolutiondate_watermark" => "2026-05-01T00:00:00.000+0000",
      "resume" => %{"since" => "2026-04-01T00:00:00.000+0000", "page_token" => "old"}
    })

    stub(fn
      %{"nextPageToken" => "t1"} -> {503, %{}}
      _ -> page([issue("ENG-1")], "t1")
    end)

    assert {:error, _} = run(source)
    assert [first, _] = requests()
    refute Map.has_key?(first, "nextPageToken")
    refute first["jql"] =~ "resolutiondate >="

    # The old watermark is gone, so the interrupted pass resumes inside the new one.
    assert Map.delete(cursor(source), "account") == %{
             "fields" => ["reporter"],
             "resolutiondate_watermark" => "2026-03-01T10:00:00.000+0000",
             "resume" => %{"since" => nil, "page_token" => "t1"}
           }
  end

  describe "the connected account" do
    setup do
      prev = Application.fetch_env!(:retrieval_node, :jira)
      on_exit(fn -> Application.put_env(:retrieval_node, :jira, prev) end)
      stub(fn _ -> page([issue("ENG-1")], nil) end)
    end

    defp connect(url, email \\ "one@example.com", site_url \\ nil) do
      jira = [base_url: url, email: email, api_token: "test-token", site_url: site_url]
      Application.put_env(:retrieval_node, :jira, jira)
    end

    test "another site or user has every issue fetched, the same only what is new" do
      source = source!()

      for {url, email, incremental?} <- [
            {"https://one.test", "one@example.com", false},
            {"https://one.test", "one@example.com", true},
            {"https://two.test", "one@example.com", false},
            {"https://two.test", "two@example.com", false},
            {"https://two.test", "two@example.com", true}
          ] do
        connect(url, email)
        assert :ok = run(source)
        assert [%{"jql" => jql}] = requests()
        assert jql =~ "resolutiondate >=" == incremental?
        refute inspect(cursor(source)) =~ "example.com"
      end
    end

    test "one connected during a run is asked by the next one, from the start" do
      source = source!()
      connect("https://one.test")

      Req.Test.stub(__MODULE__, fn conn ->
        conn = Plug.Conn.fetch_query_params(conn)
        send(self(), {:asked, conn.host, conn.query_params["nextPageToken"]})
        connect("https://two.test")
        next = if conn.query_params["nextPageToken"], do: nil, else: "t1"
        {200, body} = page([issue("ENG-1")], next)
        Req.Test.json(conn, body)
      end)

      assert :ok = run(source)
      assert_received {:asked, "one.test", nil}
      assert_received {:asked, "one.test", "t1"}
      one = cursor(source)

      assert :ok = run(source)
      assert_received {:asked, "two.test", nil}
      assert cursor(source)["account"] != one["account"]
    end

    test "issues get their links once the site behind the gateway is known" do
      source = source!()
      gateway = "https://api.atlassian.com/ex/jira/cloud"

      for site <- [nil, "https://one.test"] do
        connect(gateway, "one@example.com", site)
        Repo.delete_all(PendingChunk)
        assert :ok = run(source)
        assert_received {:request, "/ex/jira/cloud/rest/api/3/search/jql", %{"jql" => jql}}
        refute jql =~ "resolutiondate >="
        assert Repo.one!(PendingChunk).metadata["url"] == (site && site <> "/browse/ENG-1")
      end
    end

    test "an issue that only differs by its site isn't taken for unchanged" do
      source = source!()

      [one, again, two] =
        for url <- ["https://one.test", "https://one.test", "https://two.test"] do
          connect(url)
          Repo.delete_all(PendingChunk)
          assert :ok = run(source)
          Repo.one!(PendingChunk)
        end

      assert one.raw_content == two.raw_content
      assert one.natural_key == two.natural_key
      assert two.metadata["url"] == "https://two.test/browse/ENG-1"
      assert again.content_hash == one.content_hash
      assert two.content_hash != one.content_hash
    end

    test "a search left halfway isn't resumed for another one, or an unknown one" do
      for account <- ["another", nil] do
        source = source!()

        cursor!(source, %{
          "account" => account,
          "resolutiondate_watermark" => "2026-01-10T00:00:00.000+0000",
          "resume" => %{"since" => nil, "page_token" => "old"}
        })

        assert :ok = run(source)
        assert [request] = requests()
        refute Map.has_key?(request, "nextPageToken")
        refute request["jql"] =~ "resolutiondate >="
        Repo.delete!(source)
      end
    end

    test "missing credentials leave the cursor alone" do
      source = source!()
      kept = %{"account" => "one", "resolutiondate_watermark" => "2026-01-10"}
      cursor!(source, kept)
      connect(nil)

      capture_log(fn -> run(source) end)
      assert cursor(source) == kept
    end
  end
end
