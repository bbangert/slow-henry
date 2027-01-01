defmodule RetrievalNode.ReleaseSourcesTest do
  # Covers sync_sources/1 only: apply_sources/1's boot half rewrites global
  # application env, so it is exercised against a real release instead.
  # async: false: the sandbox holds the lock of `SourcesFile.apply/1` until a test ends,
  # so beside SourcesFileTest, with the same url, the two could wait for each other.
  use RetrievalNode.DataCase, async: false
  use Oban.Testing, repo: RetrievalNode.Repo

  import ExUnit.CaptureIO

  alias RetrievalNode.Ingest.Workers.RepoSync
  alias RetrievalNode.Release
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.Source

  @url "https://github.com/my-org/adr.git"

  defp write!(dir, body) do
    path = Path.join(dir, "sources.toml")
    File.write!(path, body)
    path
  end

  @tag :tmp_dir
  test "applies the file, enqueues the first sync and prints each change", %{tmp_dir: dir} do
    path = write!(dir, "[[git]]\nname = \"adr\"\nurl = \"#{@url}\"\n")

    out = capture_io(fn -> assert :ok = Release.sync_sources(path) end)

    assert out == "#{path}: 1 source(s)\n+ adr (#{@url}), first sync\n"
    assert %Source{id: id, active: true} = Repo.get_by!(Source, identifier: @url)
    assert_enqueued(worker: RepoSync, args: %{"source_id" => id})

    assert capture_io(fn -> Release.sync_sources(path) end) =~ "= adr"
  end

  @tag :tmp_dir
  test "raises, naming the file, when it is invalid", %{tmp_dir: dir} do
    path = write!(dir, "[[git]]\nname = \"adr\"\n")

    assert_raise RuntimeError, ~r/could not apply #{Regex.escape(path)}: \[\[git\]\] #1/, fn ->
      Release.sync_sources(path)
    end

    assert Repo.aggregate(Source, :count, :id) == 0
  end

  @tag :tmp_dir
  test "a file without sources deactivates nothing", %{tmp_dir: dir} do
    Repo.insert!(%Source{source_type: :git_repo, name: "adr", identifier: @url})
    path = write!(dir, "# nothing yet\n")

    assert capture_io(fn -> Release.sync_sources(path) end) =~ "no sources in it"
    assert Repo.get_by!(Source, identifier: @url).active
  end

  test "raises when the file is missing" do
    assert_raise RuntimeError, ~r/no such file/, fn ->
      Release.sync_sources("does-not-exist.toml")
    end
  end
end
