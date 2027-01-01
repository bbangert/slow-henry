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

    test "says what is wrong without quoting the file, which may hold a password" do
      git = &~s([[git]]\nname = "#{&1}"\nurl = "#{&2}"\n)

      for {body, message} <- [
            {~s([[git]]\nname = "a"\nurl = "https://me:s3cret@h/a\n), "line 3"},
            {~s([[git]]\nname = "a" "https://me:s3cret@h/a"\n), "line 2"},
            {~s([[git]]\nurl = "https://me:x"s3cret@h/a"\n), "line 2"},
            {git.("a", "https://me:x's3cret@h/a") <> git.("b", "https://me:x's3cret@h/a"),
             "duplicate url"},
            {git.("https://me:s3cret@h/a", "https://h"), "invalid name"},
            {git.("a", "https://" <> String.duplicate("s3cret", 50)), "longer than 255"},
            {git.("a", "https://h/s3cret\\u0000"), "control character"},
            {git.("a", "https://me:s3cret"), "invalid url"},
            {git.("a", "https://me:s3cret/h/a"), "invalid url"},
            {git.("a", "https://"), "invalid url"},
            {git.("a", "https:///a.git"), "invalid url"},
            {git.("a", "ssh://git@/a.git"), "invalid url"},
            {git.("a", "file://"), "invalid url"},
            {git.("a", "https://[dead]/a.git"), "invalid url"},
            {git.("a", "https://me:s3/cret@h/a"), "invalid url"},
            {git.("a", "ssh://me:s3cret@h/a"), "invalid url"},
            {git.("a", "git://me:s3cret@h/a"), "invalid url"},
            {git.("a", "https://u@[abc:deadbeef]:1/a.git"), "invalid url"},
            {~s([[git]]\nname = "a"\nurl = "file:me:s3cret://x@h"\n), "invalid url"},
            {~s([[git]]\nname = "a"\nurl = "x://me:s3cret@h"\n), "invalid url"},
            {~s([git]\ntoken = "s3cret"\n), "array of tables"},
            {~S(url = "https://me:\Us3cret12@h"), "not valid TOML"},
            {"url = \"https://me:s3cret@h\xFF\"", "not UTF-8"}
          ] do
        assert {:error, error} = SourcesFile.decode("/config/sources.toml", body)
        assert error =~ message
        refute error =~ "s3cret"
      end
    end

    test "rejects invalid entries with their position" do
      assert {:error, "[[git]] #1: `name` and `url` are required strings"} =
               SourcesFile.parse(%{"git" => [%{"name" => "adr"}]})

      assert {:error, "[[git]] #2: invalid name \"../etc\""} =
               SourcesFile.parse(%{"git" => [git("adr", @url_a), git("../etc", @url_b)]})

      assert {:error, "[[git]] #1: invalid url for \"adr\", " <> _} =
               SourcesFile.parse(%{"git" => [git("adr", "ext::sh -c id")]})

      assert {:error, "[[git]] #1: unknown key(s) branch"} =
               SourcesFile.parse(%{"git" => [git("adr", @url_a, %{"branch" => "main"})]})

      assert {:error, "[[git]] #1: `active` must be true or false"} =
               SourcesFile.parse(%{"git" => [git("adr", @url_a, %{"active" => "no"})]})
    end

    test "an scp-like url is refused with the schemes there are" do
      body = ~s([[git]]\nname = "a"\nurl = "git@github.com:o/a.git"\n)
      assert {:error, error} = SourcesFile.decode("/config/sources.toml", body)

      assert error ==
               "[[git]] #1: invalid url for \"a\", its scheme must be https, http, ssh, git " <>
                 "or file (like https://host/path)"
    end

    test "takes every usual form of url" do
      for url <-
            ~w(https://h/a https://h:8443/a https://me:p:w%2Fd@h:1/a https://h/@scope/a file:///srv/a@v1+b.git https://@h/a
                    ssh://git@h:22/~me/a.git ssh://git@[::1]:22/a https://[2001:db8:0:0:0:0:0:1]/a git://h/a file:///srv/a:b.git) do
        assert {:ok, [%{identifier: ^url}]} = SourcesFile.parse(%{"git" => [git("a", url)]})
      end
    end

    test "rejects duplicate names and urls" do
      assert {:error, "duplicate name \"adr\""} =
               SourcesFile.parse(%{"git" => [git("adr", @url_a), git("adr", @url_b)]})

      assert {:error, "duplicate url of \"adr\", \"other\""} =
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

      {:ok, entries} =
        SourcesFile.parse(%{"git" => [%{"name" => "x", "url" => "https://h/x.git"}]})

      assert {:ok, [{:add, _}]} = SourcesFile.apply(entries)
      assert %{active: true} = Repo.get!(Source, jira.id)
    end
  end

  # One row per array section, so each rule below is checked against both.
  @types [
    %{section: "git", type: :git_repo, worker: RepoSync, key: "url", a: @url_a, b: @url_b},
    %{section: "jira", type: :jira_project, worker: JiraSync, key: "project", a: "ENG", b: "OPS"}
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
        assert rest =~ inspect(t.a) or rest =~ "name" or rest =~ "url of"
      end
    end
  end

  describe "which types the file manages" do
    defp seed_all! do
      for t <- @types,
          do: Repo.insert!(%Source{source_type: t.type, name: "seed #{t.a}", identifier: t.a})
    end

    test "git always; jira and drive only when the file has a table of that type" do
      files = [
        {:git_repo, %{"git" => [git("other", @url_b)]}},
        {:jira_project, %{"jira" => [%{"project" => "OPS"}]}},
        {:drive_folder, %{"drive" => %{}}}
      ]

      for {type, file} <- files do
        Repo.delete_all(Source)
        seed_all!()
        # Two: [drive] converts one and retires the other.
        for id <- ["f-1", "f-2"], do: drive_source!(id)

        {:ok, entries} = SourcesFile.parse(file)
        assert {:ok, _} = SourcesFile.apply(entries)

        for s <- Repo.all(Source), s.identifier not in [@url_b, "OPS", "drive:me"] do
          assert s.active == s.source_type not in [:git_repo, type]
        end
      end
    end

    test "a file without any source changes nothing" do
      seed_all!()
      assert {:error, "no sources in the file" <> _} = SourcesFile.plan([])
      assert {:error, "no sources in the file" <> _} = SourcesFile.apply([])
      assert Enum.filter(Repo.all(Source), &(not &1.active)) == []
    end

    test "only an ordinary file is read", %{test: test} do
      path = Path.join(System.tmp_dir!(), "#{:erlang.phash2(test)}-#{System.os_time()}")
      {_, 0} = System.cmd("mkfifo", [path])
      on_exit(fn -> File.rm(path) end)
      assert {:error, message} = SourcesFile.load(path)
      assert message =~ "not a file"
    end

    test "a file that is too large is refused, also when that shows only while reading" do
      path = Path.join(System.tmp_dir!(), "large-#{System.os_time()}")
      on_exit(fn -> File.rm(path) end)
      File.write!(path, String.duplicate("#", 1_000_000))
      assert {:ok, body} = SourcesFile.read(path)
      assert byte_size(body) == 1_000_000
      File.write!(path, "#", [:append])
      assert {:error, message} = SourcesFile.read(path)
      assert message =~ "larger than 1 MB"

      # Linux says that this one is empty.
      with {:ok, %{size: 0}} <- File.stat("/proc/kallsyms") do
        assert {:error, message} = SourcesFile.read("/proc/kallsyms")
        assert message =~ "larger than 1 MB"
      end
    end
  end

  describe "jira entries" do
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

    test "default to the name rn.seed uses, so a seeded source is adopted" do
      assert {:ok, [%{name: "Jira: ENG"}]} =
               SourcesFile.parse(%{"jira" => [%{"project" => "ENG"}]})
    end

    test "rejects malformed project keys" do
      for project <- ["eng", "E N", ~s|E" OR project = "X|, ""] do
        assert {:error, "[[jira]] #1: invalid project key " <> _} =
                 SourcesFile.parse(%{"jira" => [%{"project" => project}]})
      end
    end
  end

  defp drive_source!(id, attrs \\ %{}) do
    Repo.insert!(
      struct(
        %Source{source_type: :drive_folder, name: "Drive: #{id}", identifier: id, config: %{}},
        attrs
      )
    )
  end

  defp apply_drive!(table) do
    {:ok, entries} = SourcesFile.parse(%{"drive" => table})
    {:ok, changes} = SourcesFile.apply(entries)
    Enum.map(changes, &SourcesFile.describe_change/1)
  end

  defp drive_sources, do: Repo.all(from s in Source, where: s.source_type == :drive_folder)

  describe "[drive]" do
    test "registers the one source with its scope and defaults, and syncs it" do
      assert ["+ Google Drive (drive:me), first sync"] = apply_drive!(%{})

      assert [%{id: id, active: true, config: config}] = drive_sources()
      assert config == %{"my_drive" => true, "shared_with_me" => false, "include" => []}
      assert_enqueued(worker: DriveSync, args: %{"source_id" => id})

      Repo.delete_all(Oban.Job)
      assert ["= Google Drive"] = apply_drive!(%{})
      refute_enqueued(worker: DriveSync)
    end

    test "a new scope updates the config and queues a sync, unless inactive" do
      apply_drive!(%{})
      Repo.delete_all(Oban.Job)

      assert ["~ Google Drive: include +0A_- +b, sync"] =
               apply_drive!(%{"include" => ["b", "0A_-"]})

      assert [%{id: id, config: %{"include" => ["0A_-", "b"]}}] = drive_sources()
      assert ["= Google Drive"] = apply_drive!(%{"include" => ["0A_-", "b"]})
      assert_enqueued(worker: DriveSync, args: %{"source_id" => id})

      Repo.delete_all(Oban.Job)
      off = %{"active" => false, "shared_with_me" => true}

      assert [
               "~ Google Drive: active true -> false, shared_with_me false -> true, include -0A_- -b"
             ] = apply_drive!(off)

      assert [%{active: false, config: %{"shared_with_me" => true}}] = drive_sources()
      refute_enqueued(worker: DriveSync)

      assert ["~ Google Drive: active false -> true, sync"] =
               apply_drive!(%{"shared_with_me" => true})

      assert_enqueued(worker: DriveSync, args: %{"source_id" => id})
    end

    test "converts a per-folder source, keeping the row its chunks hang on" do
      %{id: id} = drive_source!("root")

      assert [line] = apply_drive!(%{})

      assert line ==
               "~ Google Drive: converted from root, keeping the chunks of Docs in scope, " <>
                 "name Drive: root -> Google Drive, new scope, sync"

      assert [%{id: ^id, identifier: "drive:me", config: %{"my_drive" => true}}] = drive_sources()
      assert_enqueued(worker: DriveSync, args: %{"source_id" => id})
      assert ["= Google Drive"] = apply_drive!(%{})
    end

    test "of several, converts the oldest that syncs and says what happens to the others" do
      at = &DateTime.add(~U[2026-01-01 00:00:00.000000Z], &1, :day)
      drive_source!("denied", %{policy: :deny, inserted_at: at.(0), active: false})
      drive_source!("off", %{active: false, inserted_at: at.(0)})
      drive_source!("newer", %{inserted_at: at.(2)})
      %{id: id} = drive_source!("older", %{inserted_at: at.(1)})

      assert ["~ Google Drive: converted from older" <> _, retired] = apply_drive!(%{})
      assert retired =~ "- Drive: newer (newer): replaced by [drive], deactivated"
      assert retired =~ "chunks are kept"

      assert %{identifier: "drive:me", active: true} = Repo.get!(Source, id)
      assert [_, _, _] = for(%{active: false} = s <- drive_sources(), do: s)
    end

    test "prefers an inactive source to a denied one" do
      drive_source!("denied", %{policy: :deny, inserted_at: ~U[2026-01-01 00:00:00.000000Z]})
      drive_source!("off", %{active: false})
      assert ["~ Google Drive: converted from off" <> _, _] = apply_drive!(%{})
    end

    test "a converted source that is denied stays denied, and isn't synced" do
      drive_source!("root", %{policy: :deny})
      assert [line] = apply_drive!(%{})
      assert line =~ "not synced (policy deny)"
      assert [%{identifier: "drive:me", policy: :deny}] = drive_sources()
      refute_enqueued(worker: DriveSync)
    end

    test "an old source isn't converted once drive:me exists" do
      apply_drive!(%{})
      drive_source!("root")
      assert ["= Google Drive", "- Drive: root" <> _] = apply_drive!(%{})
    end

    test "label filters are kept in the config, and a change is a new scope" do
      apply_drive!(%{})
      a = %{"label" => "A", "values" => ["y", "x"]}
      b = %{"label" => " B", "unlabeled" => true}

      assert [
               ~s(~ Google Drive: label filter "A": none -> "x" or "y", ) <>
                 ~s(label filter "B": none -> Docs without it, sync)
             ] = apply_drive!(%{"include_labels" => [b, a]})

      assert [%{config: %{"include_labels" => filters}}] = drive_sources()

      assert filters == [
               %{"label" => "A", "values" => ["x", "y"], "unlabeled" => false},
               %{"label" => "B", "values" => [], "unlabeled" => true}
             ]

      assert ["= Google Drive"] = apply_drive!(%{"include_labels" => [a, b]})

      assert [~s(~ Google Drive: label filter "A": "x" or "y" -> "x", sync)] =
               apply_drive!(%{"include_labels" => [%{a | "values" => ["x"]}, b]})

      assert [line] = apply_drive!(%{"include_labels" => []})
      assert line =~ ~s(label filter "A": "x" -> none, label filter "B": Docs without it -> none)
      assert ["= Google Drive"] = apply_drive!(%{})
    end

    defp labels(attrs), do: %{"include_labels" => [Map.merge(%{"label" => "A"}, attrs)]}

    test "rejects what it can't make sense of" do
      for {table, message} <- [
            {%{"folder" => "x"}, "unknown key(s) folder"},
            {%{"active" => "no"}, "`active` must be true or false"},
            {%{"my_drive" => "yes"}, "`my_drive` and `shared_with_me` must be true or false"},
            {%{"shared_with_me" => 1}, "`my_drive` and `shared_with_me` must be true or false"},
            {%{"include" => "0A"}, "`include` must be a list"},
            {%{"include" => ["https://drive.google.com/x"]}, "invalid id"},
            {%{"include" => ["root"]}, "invalid id"},
            {%{"include" => [1]}, "invalid id"},
            {%{"include" => ["a", "a"]}, "duplicate id"},
            {%{"my_drive" => false}, "nothing to index"},
            {%{"include_labels" => "x"}, "`include_labels` must be an array of tables"},
            {%{"include_labels" => ["x"]}, "`label` is a required string"},
            {%{"include_labels" => [%{"values" => ["a"]}]}, "`label` is a required string"},
            {labels(%{"label" => " "}), "`label` is empty"},
            {labels(%{"value" => ["a"]}), "unknown key(s) value"},
            {labels(%{"values" => "a"}), "`values` must be a list"},
            {labels(%{"values" => [""]}), "`values` must be a list"},
            {labels(%{"values" => ["a"], "unlabeled" => "no"}), "`unlabeled` must be true or"},
            {labels(%{}), "no Doc can pass"},
            {%{
               "include_labels" => [
                 %{"label" => "A", "unlabeled" => true},
                 %{"label" => "a ", "values" => ["x"]}
               ]
             }, "two `include_labels` for"}
          ] do
        assert {:error, "[drive]: " <> error} = SourcesFile.parse(%{"drive" => table})
        assert error =~ message
      end
    end

    test "the old [[drive]] tables are refused with the way out" do
      for old <- [[%{"folder" => "root"}], "root"] do
        assert {:error, message} = SourcesFile.parse(%{"drive" => old})
        assert message =~ "must be one table ([drive]"
      end
    end

    test "the commented example is a valid table" do
      toml =
        "sources.example.toml"
        |> File.read!()
        |> String.split("# [drive]")
        |> List.last()
        |> String.replace(~r/^# (?=\w+ = |\[\[)/m, "")

      assert {:ok, %{"drive" => table}} = Toml.decode("[drive]" <> toml)
      assert map_size(table) == 4
      assert {:ok, [_]} = SourcesFile.parse(%{"drive" => table})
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

      queued = fn -> Enum.map(all_enqueued(worker: PullRequestSync), & &1.args["source_id"]) end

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

    test "rejects a pull_requests, issues or releases that isn't a boolean, or outside github.com" do
      for key <- ~w(pull_requests issues releases) do
        parse = &SourcesFile.parse(%{"git" => [git("adr", &1, %{key => &2})]})

        assert {:error, "[[git]] #1: `#{key}` must be true or false"} == parse.(@url_a, "yes")
        assert {:ok, [%{options: %{^key => true}}]} = parse.(@url_a, true)
        assert {:ok, _} = parse.("https://gitlab.com/my-org/adr.git", false)

        assert {:error, "[[git]] #1: `#{key}` needs a github.com url"} ==
                 parse.("https://gitlab.com/my-org/adr.git", true)
      end
    end

    test "checks the other options about pull requests, and what each needs" do
      parse = fn options -> SourcesFile.parse(%{"git" => [git("adr", @url_a, options)]}) end
      on = %{"pull_requests" => true, "open_pull_requests" => true}

      assert {:ok, [%{options: options}]} =
               parse.(Map.merge(on, %{"bot_pull_requests" => false, "max_age" => "2y"}))

      assert options == Map.put(on, "max_age", "2y")
      assert {:ok, _} = parse.(%{"issues" => true, "max_age" => "2y"})

      for {options, error} <- [
            {%{on | "open_pull_requests" => 1}, "`open_pull_requests` must be true or false"},
            {%{"open_pull_requests" => true},
             "`open_pull_requests` needs `pull_requests = true`"},
            {%{"pull_requests" => true, "bot_pull_requests" => true},
             "`bot_pull_requests` needs `open_pull_requests = true`"},
            {%{"max_age" => "2y"},
             "`max_age` needs `pull_requests = true` or `issues = true` or `releases = true`"},
            {Map.put(on, "max_age", "2 years"),
             ~s(`max_age` must be a number from 1 to 999 and d, w, m or y, like "2y")}
          ],
          do: assert(parse.(options) == {:error, "[[git]] #1: " <> error})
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
