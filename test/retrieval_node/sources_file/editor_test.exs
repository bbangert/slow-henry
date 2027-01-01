defmodule RetrievalNode.SourcesFile.EditorTest do
  # async: false: the watcher has a name.
  use RetrievalNode.DataCase, async: false
  use Oban.Testing, repo: RetrievalNode.Repo

  import ExUnit.CaptureLog

  alias RetrievalNode.Ingest.Workers.RepoSync
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.Source
  alias RetrievalNode.SourcesFile
  alias RetrievalNode.SourcesFile.{Editor, Watcher}

  @moduletag :tmp_dir

  @file_body """
  # A comment.
  [[git]]
  name = "a"
  url = "https://me:s3cret@h/a.git"

  [[git]]
  name = "b"
  url = "file:///srv/b.git"
  active = false
  """

  setup %{tmp_dir: dir} do
    path = Path.join(dir, "sources.toml")
    File.write!(path, @file_body)
    %{path: path}
  end

  defp version(path) do
    {:ok, _document, version} = Editor.load(path)
    version
  end

  defp kept, do: [%{"name" => "a", "keep" => 0}, %{"name" => "b", "keep" => 1, "active" => false}]
  defp added(name), do: %{"name" => name, "url" => "https://h/#{name}.git"}

  test "what is written reads back the same, whatever is in it", %{tmp_dir: dir} do
    odd = ~S(a "b" \c #[x] = ') <> "é \d\t"

    document = %{
      "git" => [
        %{
          "name" => "a",
          "url" => "https://github.com/o/a.git",
          "exclude" => ["docs/*", ~S(a "b" \c #[x] = é)]
        },
        %{
          "name" => ".github",
          "url" => "https://github.com/o/.github",
          "active" => false,
          "pull_requests" => true,
          "open_pull_requests" => true,
          "bot_pull_requests" => true,
          "issues" => true,
          "max_age" => "2y"
        }
      ],
      "jira" => [
        %{"project" => "ENG", "assignee" => true, "parent" => true},
        %{"project" => "OPS", "active" => false}
      ],
      "drive" => %{
        "my_drive" => false,
        "shared_with_me" => true,
        "include" => ["1b", "0A"],
        "active" => false,
        "include_labels" => [
          %{"label" => odd, "values" => ["x, y", "z"]},
          %{"label" => "B", "unlabeled" => true}
        ]
      }
    }

    {:ok, entries} = SourcesFile.parse(document)
    assert SourcesFile.decode("f", Editor.encode(entries)) == {:ok, entries}
    assert length(entries) == 5

    assert SourcesFile.decode("f", Editor.encode([])) == {:ok, []}

    # Nor does a page that changes nothing.
    path = Path.join(dir, "all.toml")
    File.write!(path, Editor.encode(entries))
    {:ok, document, version} = Editor.load(path)
    assert {:ok, body} = Editor.save(path, document, version)
    assert SourcesFile.decode("f", body) == {:ok, entries}
  end

  # A new option must be written too, or saving would drop it from the file.
  test "every option of the example file is written" do
    body =
      "sources.example.toml" |> File.read!() |> String.replace(~r/^# ?(?=[\[a-z_]+.* ?=|\[)/m, "")

    {:ok, entries} = SourcesFile.decode("f", body)
    assert Enum.map(entries, & &1.source_type) |> Enum.uniq() |> length() == 3
    assert SourcesFile.decode("f", Editor.encode(entries)) == {:ok, entries}
  end

  test "a page doesn't see passwords, and the urls it keeps are put back", %{path: path} do
    {:ok, document, version} = Editor.load(path)
    refute inspect(document) =~ "s3cret"

    assert [%{"keep" => 0, "url" => "https://…@h/a.git"}, %{"keep" => 1, "active" => false}] =
             document["git"]

    document = Map.update!(document, "git", &(&1 ++ [added("c")]))
    assert {:ok, lines} = Editor.preview(path, document, version)
    assert length(lines) == 3
    refute inspect(lines) =~ "s3cret"
    assert File.read!(path) == @file_body

    assert {:ok, body} = Editor.save(path, document, version)
    assert body == File.read!(path)
    {:ok, entries} = SourcesFile.load(path)

    assert Enum.map(entries, & &1.identifier) ==
             ["https://me:s3cret@h/a.git", "file:///srv/b.git", "https://h/c.git"]
  end

  test "only https urls without a password can be added", %{path: path} do
    for url <- [
          "file:///etc",
          "http://h/x",
          "ssh://git@h/x",
          "https://me:s3cret@h/x",
          "https://s3cret@h/x",
          "https:///x",
          "https://h/a b",
          ""
        ] do
      document = %{"git" => kept() ++ [%{"name" => "c", "url" => url}]}
      assert {:error, message} = Editor.save(path, document, version(path))
      assert message =~ "https://"
      refute message =~ "s3cret"
    end

    assert File.read!(path) == @file_body
  end

  test "nothing is written for another version, a position that isn't there, or what is invalid",
       %{path: path} do
    version = version(path)

    for {item, error} <- [
          {%{"name" => "c", "keep" => 2}, :changed},
          {%{"name" => "c", "keep" => -1}, "needs a URL"},
          {%{"name" => "../c", "url" => "https://h/c"}, "invalid name"},
          {%{"name" => "a", "url" => "https://h/c"}, "duplicate name"},
          {%{"name" => "c", "url" => "https://h/c", "nope" => 1}, "unknown key"}
        ] do
      assert {:error, reason} = Editor.save(path, %{"git" => kept() ++ [item]}, version)
      if is_atom(error), do: assert(reason == error), else: assert(reason =~ error)
    end

    assert {:error, "no sources" <> _} = Editor.save(path, %{"git" => []}, version)
    assert File.read!(path) == @file_body

    File.write!(path, @file_body <> "\n")
    assert Editor.save(path, %{"git" => kept()}, version) == {:error, :changed}
    assert Editor.preview(path, %{"git" => kept()}, version) == {:error, :changed}
    assert Editor.save(path, %{"git" => [added("c")]}, nil) == {:error, :changed}
  end

  test "an edit made while the database is asked isn't lost", %{path: path, tmp_dir: dir} do
    version = version(path)
    edit = fn _event, _times, _query, _config -> File.write!(path, "# edited\n") end
    :telemetry.attach("edit", [:retrieval_node, :repo, :query], edit, nil)
    on_exit(fn -> :telemetry.detach("edit") end)

    assert Editor.save(path, %{"git" => kept()}, version) == {:error, :changed}
    assert File.read!(path) == "# edited\n"
    assert File.ls!(dir) == ["sources.toml"]
  end

  test "a file that isn't there is created, for the server alone", %{tmp_dir: dir} do
    path = Path.join(dir, "new.toml")
    assert {:ok, %{"git" => []}, nil} = Editor.load(path)
    assert {:ok, _} = Editor.save(path, %{"git" => [added("c")]}, nil)
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
  end

  test "the permissions stay, and nothing else is left behind", %{path: path, tmp_dir: dir} do
    File.chmod!(path, 0o640)
    File.write!(path <> ".new", "interrupted")
    assert {:ok, _} = Editor.save(path, %{"git" => kept()}, version(path))
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o640
    assert File.ls!(dir) == ["sources.toml"]
  end

  test "a link isn't replaced, and a directory that can't be written is explained",
       %{path: path, tmp_dir: dir} do
    link = Path.join(dir, "link.toml")
    File.ln_s!(path, link)
    assert {:error, message} = Editor.save(link, %{"git" => kept()}, version(link))
    assert message =~ "link"
    assert File.read!(path) == @file_body

    File.chmod!(dir, 0o500)
    on_exit(fn -> File.chmod!(dir, 0o700) end)
    assert {:error, message} = Editor.save(path, %{"git" => kept()}, version(path))
    assert message =~ "may only read it"
    assert File.read!(path) == @file_body
  end

  test "the watcher writes the file and applies it at once", %{path: path} do
    assert Watcher.save(%{"git" => kept()}, version(path)) == {:error, :not_watched}
    pid = start_supervised!({Watcher, path: path, interval_ms: :timer.hours(1)})

    log =
      capture_log(fn ->
        assert Watcher.save(%{"git" => kept() ++ [added("c")]}, version(path)) == :ok
      end)

    refute log =~ "s3cret"
    refute inspect(:sys.get_state(pid)) =~ "s3cret"
    assert %{error: nil, applied_at: %DateTime{}} = Watcher.status()
    assert Repo.get_by!(Source, name: "c").active
    assert_enqueued(worker: RepoSync)

    assert Watcher.save(%{"git" => []}, version(path)) |> elem(0) == :error
    assert Repo.get_by!(Source, name: "c").active
  end
end
