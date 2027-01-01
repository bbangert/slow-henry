defmodule RetrievalNode.SourcesFileTest do
  use RetrievalNode.DataCase, async: true
  use Oban.Testing, repo: RetrievalNode.Repo

  alias RetrievalNode.Ingest.SyncCursor
  alias RetrievalNode.Ingest.Workers.{DriveSync, JiraSync, PullRequestSync, RepoSync}
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.Source
  alias RetrievalNode.SourcesFile

  @url_a "https://github.com/my-org/adr.git"
  @url_b "https://github.com/my-org/other.git"

  defp git(name, url, extra \\ %{}), do: Map.merge(%{"name" => name, "url" => url}, extra)

  defp source!(name, url, active \\ true) do
    Repo.insert!(%Source{source_type: :git_repo, name: name, identifier: url, active: active})
  end

  describe "load/1 and parse/1" do
    @tag :tmp_dir
    test "reads [[git]] tables, active defaults to true", %{tmp_dir: dir} do
      path = Path.join(dir, "sources.toml")

      File.write!(path, """
      [[git]]
      name = "adr"
      url = "#{@url_a}"

      [[git]]
      name = "snitun"
      url = "#{@url_b}"
      active = false
      """)

      assert {:ok,
              [
                %{source_type: :git_repo, name: "adr", identifier: @url_a, active: true},
                %{source_type: :git_repo, name: "snitun", identifier: @url_b, active: false}
              ]} = SourcesFile.load(path)
    end

    test "the committed sources.example.toml is valid" do
      assert {:ok, [_ | _]} = SourcesFile.load("sources.example.toml")
    end

    test "an empty document means no git sources" do
      assert {:ok, []} = SourcesFile.parse(%{})
    end

    test "reports a missing file" do
      assert {:error, "cannot read /nope/sources.toml" <> _} =
               SourcesFile.load("/nope/sources.toml")
    end

    test "rejects invalid entries with their position" do
      assert {:error, "[[git]] #1: `name` and `url` are required strings"} =
               SourcesFile.parse(%{"git" => [%{"name" => "adr"}]})

      assert {:error, "[[git]] #2: invalid name \"../etc\""} =
               SourcesFile.parse(%{"git" => [git("adr", @url_a), git("../etc", @url_b)]})

      assert {:error, "[[git]] #1: invalid url \"ext::sh -c id\""} =
               SourcesFile.parse(%{"git" => [git("adr", "ext::sh -c id")]})

      assert {:error, "[[git]] #1: unknown key(s) branch"} =
               SourcesFile.parse(%{"git" => [git("adr", @url_a, %{"branch" => "main"})]})

      assert {:error, "[[git]] #1: `active` must be true or false"} =
               SourcesFile.parse(%{"git" => [git("adr", @url_a, %{"active" => "no"})]})
    end

    test "rejects duplicate names and urls" do
      assert {:error, "duplicate name \"adr\""} =
               SourcesFile.parse(%{"git" => [git("adr", @url_a), git("adr", @url_b)]})

      assert {:error, "duplicate url " <> _} =
               SourcesFile.parse(%{"git" => [git("adr", @url_a), git("other", @url_a)]})
    end

    test "accepts a leading dot in names like .github" do
      assert {:ok, [%{name: ".github"}]} = SourcesFile.parse(%{"git" => [git(".github", @url_a)]})
    end

    test "rejects names that are just a dot or path traversal patterns" do
      invalid_names = [".", "..", "..github", ".-x", "./x", "../etc"]

      Enum.each(invalid_names, fn invalid_name ->
        assert {:error, "[[git]] #1: invalid name " <> _} =
                 SourcesFile.parse(%{"git" => [git(invalid_name, @url_a)]})
      end)
    end
  end

  describe "apply/1" do
    test "adds new sources and queues their first sync" do
      {:ok, entries} = SourcesFile.parse(%{"git" => [git("adr", @url_a)]})

      assert {:ok, [{:add, _}]} = SourcesFile.apply(entries)

      source = Repo.get_by!(Source, identifier: @url_a)
      assert %{name: "adr", active: true, source_type: :git_repo} = source
      assert_enqueued(worker: RepoSync, args: %{"source_id" => source.id})
    end

    test "is idempotent: a second apply changes nothing" do
      existing = source!("adr", @url_a)
      {:ok, entries} = SourcesFile.parse(%{"git" => [git("adr", @url_a)]})

      assert {:ok, [{:unchanged, %{id: id}}]} = SourcesFile.apply(entries)
      assert id == existing.id
      refute_enqueued(worker: RepoSync)
    end

    test "deactivates sources missing from the file without deleting them" do
      kept = source!("adr", @url_a)
      gone = source!("snitun", @url_b)
      {:ok, entries} = SourcesFile.parse(%{"git" => [git("adr", @url_a)]})

      assert {:ok, changes} = SourcesFile.apply(entries)
      assert {:deactivate, %{id: gone.id}} in Enum.map(changes, &strip/1)

      assert %{active: false} = Repo.get!(Source, gone.id)
      assert %{active: true} = Repo.get!(Source, kept.id)
    end

    test "re-activating a source queues a sync; a rename does not" do
      inactive = source!("snitun", @url_b, false)
      renamed = source!("adr-old", @url_a)

      {:ok, entries} =
        SourcesFile.parse(%{"git" => [git("adr", @url_a), git("snitun", @url_b)]})

      assert {:ok, _} = SourcesFile.apply(entries)

      assert %{name: "adr"} = Repo.get!(Source, renamed.id)
      assert %{active: true} = Repo.get!(Source, inactive.id)
      assert_enqueued(worker: RepoSync, args: %{"source_id" => inactive.id})
      refute_enqueued(worker: RepoSync, args: %{"source_id" => renamed.id})
    end

    test "re-activating a deny-policy source updates it but queues no sync" do
      denied =
        Repo.insert!(%Source{
          source_type: :git_repo,
          name: "snitun",
          identifier: @url_b,
          active: false,
          policy: :deny
        })

      {:ok, entries} = SourcesFile.parse(%{"git" => [git("snitun", @url_b)]})

      assert {:ok, _} = SourcesFile.apply(entries)

      assert %{active: true, policy: :deny} = Repo.get!(Source, denied.id)
      refute_enqueued(worker: RepoSync)
    end

    test "leaves types the file never mentions alone" do
      jira =
        Repo.insert!(%Source{
          source_type: :jira_project,
          name: "Jira: CLOUD",
          identifier: "CLOUD"
        })

      assert {:ok, []} = SourcesFile.apply([])
      assert %{active: true} = Repo.get!(Source, jira.id)
    end
  end

  # One row per source type, so each rule below is checked against all three.
  @types [
    %{section: "git", type: :git_repo, worker: RepoSync, key: "url", a: @url_a, b: @url_b},
    %{section: "jira", type: :jira_project, worker: JiraSync, key: "project", a: "ENG", b: "OPS"},
    %{section: "drive", type: :drive_folder, worker: DriveSync, key: "folder", a: "f-1", b: "f_2"}
  ]

  defp table(%{section: "git", a: a}, id, extra),
    do: git(if(id == a, do: "adr", else: "other"), id, extra)

  defp table(t, id, extra), do: Map.put(extra, t.key, id)

  defp entries!(t, tables) do
    {:ok, entries} = SourcesFile.parse(%{t.section => tables})
    entries
  end

  defp find(t, id), do: Repo.get_by(Source, source_type: t.type, identifier: id)

  for t <- @types do
    @t t

    describe "[[#{t.section}]]" do
      test "add, unchanged, deactivate, re-activate: a sync is queued only on add and return" do
        t = @t
        both = entries!(t, [table(t, t.a, %{}), table(t, t.b, %{})])
        only_a = entries!(t, [table(t, t.a, %{})])

        assert {:ok, [{:add, _}, {:add, _}]} = SourcesFile.apply(both)
        %{id: a} = find(t, t.a)
        %{id: b} = find(t, t.b)
        assert_enqueued(worker: t.worker, args: %{"source_id" => a})
        assert_enqueued(worker: t.worker, args: %{"source_id" => b})

        assert {:ok, [{:unchanged, _}, {:unchanged, _}]} = SourcesFile.apply(both)

        Repo.delete_all(Oban.Job)
        assert {:ok, [{:unchanged, _}, {:deactivate, _}]} = SourcesFile.apply(only_a)
        assert %{active: false} = find(t, t.b)
        refute_enqueued(worker: t.worker)

        assert {:ok, [{:unchanged, _}, {:update, _, _}]} = SourcesFile.apply(both)
        assert %{active: true, id: ^b} = find(t, t.b)
        assert_enqueued(worker: t.worker, args: %{"source_id" => b})
        refute_enqueued(worker: t.worker, args: %{"source_id" => a})
      end

      test "`active = false` registers without syncing and deactivates a known source" do
        t = @t
        off = entries!(t, [table(t, t.a, %{"active" => false})])

        assert {:ok, [{:add, _}]} = SourcesFile.apply(off)
        assert %{active: false} = find(t, t.a)
        refute_enqueued(worker: t.worker)

        assert {:ok, _} = SourcesFile.apply(entries!(t, [table(t, t.a, %{})]))
        assert {:ok, [{:update, _, _}]} = SourcesFile.apply(off)
        assert %{active: false} = find(t, t.a)
      end

      test "rejects unknown keys, a non-boolean active, non-tables and duplicates" do
        t = @t
        parse = &SourcesFile.parse(%{t.section => &1})
        prefix = "[[#{t.section}]] #1: "

        assert parse.([table(t, t.a, %{"branch" => "x"})]) ==
                 {:error, prefix <> "unknown key(s) branch"}

        assert parse.([table(t, t.a, %{"active" => "no"})]) ==
                 {:error, prefix <> "`active` must be true or false"}

        for bad <- [%{}, "text"] do
          assert {:error, message} = parse.([bad])
          assert message =~ prefix
          assert message =~ "required"
        end

        assert {:error, message} = parse.("text")
        assert message =~ "must be an array of tables"

        assert {:error, "duplicate " <> rest} = parse.([table(t, t.a, %{}), table(t, t.a, %{})])
        assert rest =~ inspect(t.a) or rest =~ "name"
      end
    end
  end

  describe "which types the file manages" do
    defp seed_all! do
      for t <- @types,
          do: Repo.insert!(%Source{source_type: t.type, name: "seed #{t.a}", identifier: t.a})
    end

    test "git always; jira and drive only when the file has a table of that type" do
      for t <- @types do
        Repo.delete_all(Source)
        seed_all!()

        assert {:ok, _} = SourcesFile.apply(entries!(t, [table(t, t.b, %{})]))

        for other <- @types do
          managed? = other.type in [:git_repo, t.type]
          assert find(other, other.a).active == not managed?
        end
      end
    end

    test "an empty file only retires git sources" do
      seed_all!()
      assert {:ok, [{:deactivate, %{source_type: :git_repo}}]} = SourcesFile.apply([])
    end
  end

  describe "jira and drive entries" do
    test "default to the names rn.seed uses, so seeded sources are adopted" do
      assert {:ok, [%{name: "Jira: ENG"}, %{name: "Drive: root"}]} =
               SourcesFile.parse(%{
                 "jira" => [%{"project" => "ENG"}],
                 "drive" => [%{"folder" => "root"}]
               })
    end

    test "a jira project's optional fields are written to its config, other keys kept" do
      t = Enum.at(@types, 1)
      jira = fn extra -> entries!(t, [table(t, t.a, extra)]) end

      assert [%{fields: ["assignee", "parent"]}] =
               jira.(%{"parent" => true, "reporter" => false, "assignee" => true})

      assert {:ok, [{:add, _}]} = SourcesFile.apply(jira.(%{"assignee" => true}))
      source = find(t, t.a)
      assert source.config == %{"assignee" => true}

      source
      |> Source.update_changeset(%{config: %{"assignee" => true, "x" => 1}})
      |> Repo.update!()

      assert {:ok, [{:unchanged, _}]} = SourcesFile.apply(jira.(%{"assignee" => true}))

      Repo.delete_all(Oban.Job)
      assert {:ok, [change]} = SourcesFile.apply(jira.(%{"parent" => true}))

      assert SourcesFile.describe_change(change) ==
               ~s|~ Jira: ENG: fields ["assignee"] -> ["parent"], sync|

      assert find(t, t.a).config == %{"parent" => true, "x" => 1}
      assert_enqueued(worker: JiraSync, args: %{"source_id" => source.id})
    end

    test "changing the fields of an inactive jira project queues no sync" do
      t = Enum.at(@types, 1)
      off = fn extra -> entries!(t, [table(t, t.a, Map.put(extra, "active", false))]) end

      assert {:ok, _} = SourcesFile.apply(off.(%{}))
      assert {:ok, [{:update, _, _}]} = SourcesFile.apply(off.(%{"reporter" => true}))
      assert find(t, t.a).config == %{"reporter" => true}
      refute_enqueued(worker: JiraSync)
    end

    test "rejects a non-boolean jira field, and fields on other types" do
      assert {:error, "[[jira]] #1: `parent` must be true or false"} =
               SourcesFile.parse(%{"jira" => [%{"project" => "ENG", "parent" => "yes"}]})

      assert {:error, "[[git]] #1: unknown key(s) assignee"} =
               SourcesFile.parse(%{"git" => [git("adr", @url_a, %{"assignee" => true})]})
    end

    test "a drive rename updates the name only, pinning no mirror slug" do
      t = Enum.at(@types, 2)
      assert {:ok, _} = SourcesFile.apply(entries!(t, [table(t, t.a, %{})]))

      assert {:ok, [change]} =
               SourcesFile.apply(entries!(t, [table(t, t.a, %{"name" => "handbook"})]))

      assert SourcesFile.describe_change(change) == "~ handbook: name Drive: f-1 -> handbook"
      assert %{name: "handbook", config: config} = find(t, t.a)
      assert config == %{}
    end

    test "a git slug does not collide with a drive name" do
      assert {:ok, _} =
               SourcesFile.apply([
                 %{source_type: :drive_folder, identifier: "f", name: "adr", active: true}
               ])

      assert {:ok, entries} =
               SourcesFile.parse(%{
                 "git" => [git("adr", @url_a)],
                 "drive" => [%{"folder" => "f", "name" => "adr"}]
               })

      assert {:ok, _} = SourcesFile.plan(entries)
    end

    test "rejects malformed identifiers and names" do
      for project <- ["eng", "E N", ~s|E" OR project = "X|, ""] do
        assert {:error, "[[jira]] #1: invalid project key " <> _} =
                 SourcesFile.parse(%{"jira" => [%{"project" => project}]})
      end

      for folder <- ["a/b", "", "../x"] do
        assert {:error, "[[drive]] #1: invalid folder id " <> _} =
                 SourcesFile.parse(%{"drive" => [%{"folder" => folder}]})
      end

      assert {:error, "[[drive]] #1: `name` must be a non-empty string"} =
               SourcesFile.parse(%{"drive" => [%{"folder" => "f", "name" => " "}]})

      assert {:error, "duplicate name \"x\""} =
               SourcesFile.parse(%{
                 "drive" => [%{"folder" => "a", "name" => "x"}, %{"folder" => "b", "name" => "x"}]
               })
    end
  end

  describe "git options" do
    test "exclude is written to config, other keys kept, and a change queues a sync" do
      source = source!("adr", @url_a)
      source |> Ecto.Changeset.change(config: %{"mirror_slug" => "old"}) |> Repo.update!()
      apply_git = &SourcesFile.apply(elem(SourcesFile.parse(%{"git" => [&1]}), 1))
      entry = git("adr", @url_a, %{"exclude" => ["docs"]})

      assert {:ok, [{:update, _, _} = change]} = apply_git.(entry)
      assert SourcesFile.describe_change(change) == ~s|~ adr: exclude unset -> ["docs"], sync|
      assert_enqueued(worker: RepoSync, args: %{"source_id" => source.id})

      assert Repo.get!(Source, source.id).config == %{
               "mirror_slug" => "old",
               "exclude" => ["docs"]
             }

      assert {:ok, [{:unchanged, _}]} = apply_git.(entry)

      # Empty and absent are the same.
      assert {:ok, [{:update, _, _}]} = apply_git.(%{entry | "exclude" => []})
      assert Repo.get!(Source, source.id).config == %{"mirror_slug" => "old"}
      assert {:ok, [{:unchanged, _}]} = apply_git.(git("adr", @url_a))
    end

    test "pull_requests queues their sync when turned on, and when turned off again" do
      apply_git = &SourcesFile.apply(elem(SourcesFile.parse(%{"git" => [&1]}), 1))
      on = git("adr", @url_a, %{"pull_requests" => true})

      queued = fn ->
        for job <- all_enqueued(worker: PullRequestSync), do: job.args["source_id"]
      end

      assert {:ok, [{:add, _}]} = apply_git.(on)
      source = Repo.get_by!(Source, identifier: @url_a)
      assert source.config == %{"pull_requests" => true}
      assert queued.() == [source.id]

      # As its first sync leaves it.
      SyncCursor.put!(source.id, %{"pull_requests" => %{"watermark" => nil}})
      Repo.delete_all(Oban.Job)
      assert {:ok, [{:unchanged, _}]} = apply_git.(on)
      assert queued.() == []

      assert {:ok, [{:update, _, _} = change]} = apply_git.(%{on | "pull_requests" => false})
      assert SourcesFile.describe_change(change) == "~ adr: pull_requests true -> unset, sync"
      assert Repo.reload!(source).config == %{}
      assert queued.() == [source.id]
    end

    test "rejects a pull_requests that isn't a boolean, or outside github.com" do
      parse = &SourcesFile.parse(%{"git" => [git("adr", &1, %{"pull_requests" => &2})]})

      assert {:error, "[[git]] #1: `pull_requests` must be true or false"} = parse.(@url_a, "yes")

      assert {:error, "[[git]] #1: `pull_requests` needs a github.com url"} =
               parse.("https://gitlab.com/my-org/adr.git", true)

      assert {:ok, _} = parse.("https://gitlab.com/my-org/adr.git", false)
    end

    test "rejects an exclude that isn't a list of patterns" do
      for bad <- ["docs", [1], [""], [" "], ["!"], ["/"], ["./docs"], ["a//b"], ["!!a"], ["a "]] do
        assert {:error, "[[git]] #1: `exclude` must be a list of path patterns"} =
                 SourcesFile.parse(%{"git" => [git("adr", @url_a, %{"exclude" => bad})]})
      end
    end
  end

  describe "config and slugs" do
    test "an unchanged entry leaves a source's config intact" do
      s =
        Repo.insert!(%Source{
          source_type: :git_repo,
          name: "adr",
          identifier: @url_a,
          config: %{"mirror_slug" => "adr-old", "other" => 1}
        })

      {:ok, entries} = SourcesFile.parse(%{"git" => [git("adr", @url_a)]})

      assert {:ok, [{:unchanged, _}]} = SourcesFile.plan(entries)
      assert {:ok, _} = SourcesFile.apply(entries)
      assert %{config: %{"mirror_slug" => "adr-old", "other" => 1}} = Repo.get!(Source, s.id)
    end

    test "renaming pins the old slug, keeping other config" do
      s =
        Repo.insert!(%Source{
          source_type: :git_repo,
          name: "adr-old",
          identifier: @url_a,
          config: %{"other" => 1}
        })

      {:ok, entries} = SourcesFile.parse(%{"git" => [git("adr", @url_a)]})
      assert {:ok, _} = SourcesFile.apply(entries)

      assert %{name: "adr", config: %{"mirror_slug" => "adr-old", "other" => 1}} =
               Repo.get!(Source, s.id)
    end

    test "renaming leaves an existing mirror_slug alone" do
      s =
        Repo.insert!(%Source{
          source_type: :git_repo,
          name: "adr-old",
          identifier: @url_a,
          config: %{"mirror_slug" => "pinned"}
        })

      {:ok, entries} = SourcesFile.parse(%{"git" => [git("adr", @url_a)]})
      assert {:ok, _} = SourcesFile.apply(entries)

      assert %{name: "adr", config: %{"mirror_slug" => "pinned"}} = Repo.get!(Source, s.id)
    end

    test "an add that reuses an inactive source's slug is rejected" do
      source!("adr", @url_a, false)
      {:ok, entries} = SourcesFile.parse(%{"git" => [git("adr", @url_b)]})

      assert {:error, msg} = SourcesFile.plan(entries)
      assert msg =~ ~s|name "adr" is already the mirror slug of #{@url_a} (inactive)|
      assert {:error, ^msg} = SourcesFile.apply(entries)
      refute Repo.get_by(Source, identifier: @url_b)
    end

    test "changing a url while keeping the name is rejected" do
      source!("adr", @url_a)
      {:ok, entries} = SourcesFile.parse(%{"git" => [git("adr", @url_b)]})

      assert {:error, msg} = SourcesFile.plan(entries)
      assert msg =~ "#{@url_a} (active)"
      assert %{active: true} = Repo.get_by!(Source, identifier: @url_a)
    end

    test "an add that reuses a renamed source's pinned slug is rejected" do
      Repo.insert!(%Source{
        source_type: :git_repo,
        name: "adr",
        identifier: @url_a,
        config: %{"mirror_slug" => "adr-old"}
      })

      {:ok, entries} =
        SourcesFile.parse(%{"git" => [git("adr", @url_a), git("adr-old", @url_b)]})

      assert {:error, "name \"adr-old\" is already the mirror slug of " <> _} =
               SourcesFile.plan(entries)
    end
  end

  describe "Mix.Tasks.Rn.Sources.parse_args!/1" do
    alias Mix.Tasks.Rn.Sources, as: Task

    test "accepts known switches" do
      assert [dry_run: true, file: "x.toml"] = Task.parse_args!(["--dry-run", "--file", "x.toml"])
    end

    test "rejects invalid switches, missing values and positional args" do
      assert_raise Mix.Error, ~r/invalid option.*--dryrun/, fn ->
        Task.parse_args!(["--dryrun"])
      end

      assert_raise Mix.Error, ~r/invalid option.*--file/, fn -> Task.parse_args!(["--file"]) end

      assert_raise Mix.Error, ~r/unexpected argument.*extra/, fn ->
        Task.parse_args!(["extra"])
      end
    end
  end

  defp strip({:deactivate, s}), do: {:deactivate, %{id: s.id}}
  defp strip(other), do: other
end
