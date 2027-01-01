defmodule RetrievalNode.SourcesFile.WatcherTest do
  use RetrievalNode.DataCase, async: false
  use Oban.Testing, repo: RetrievalNode.Repo

  import ExUnit.CaptureLog
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias RetrievalNode.Ingest.Workers.RepoSync
  alias RetrievalNode.Release
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.Source
  alias RetrievalNode.SourcesFile.Watcher

  @endpoint RetrievalNodeWeb.Endpoint
  @moduletag :tmp_dir
  @moduletag :capture_log

  setup %{tmp_dir: dir} do
    previous = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: previous) end)
    %{path: Path.join(dir, "sources.toml")}
  end

  defp toml(names, user \\ "") do
    Enum.map_join(names, "\n", fn name ->
      ~s([[git]]\nname = "#{name}"\nurl = "https://#{user}github.com/acme/#{name}.git"\n)
    end)
  end

  # The first check is done when this returns; the others are up to the test.
  defp start(path) do
    pid = start_supervised!({Watcher, path: path, interval_ms: :timer.hours(1)})
    wait(pid)
    pid
  end

  defp check(pid, times \\ 1) do
    for _ <- 1..times, do: send(pid, :check)
    wait(pid)
    Watcher.status()
  end

  # Until it has done everything sent to it.
  defp wait(pid), do: :sys.get_state(pid, :infinity)

  defp eventually(fun, tries \\ 500) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("it didn't happen")
      true -> Process.sleep(10) && eventually(fun, tries - 1)
    end
  end

  defp active, do: Repo.all(from s in Source, where: s.active, select: s.name, order_by: s.name)

  test "applies the file after the start, then only when its content changes", %{path: path} do
    File.write!(path, toml(["a"]))
    pid = start(path)
    assert %{applied_at: %DateTime{} = first, error: nil, path: ^path} = check(pid)
    assert active() == ["a"]
    assert_enqueued(worker: RepoSync)

    File.touch!(path)
    assert %{applied_at: ^first} = check(pid, 3)

    File.write!(path, toml(["b"]))
    log = capture_log(fn -> check(pid, 2) end)
    assert log =~ "+ b (https://github.com/acme/b.git)"
    assert log =~ "- a: not in file"
    assert active() == ["b"]
  end

  test "checks again and again by itself", %{path: path} do
    File.write!(path, toml(["a"]))

    capture_log(fn ->
      start_supervised!({Watcher, path: path, interval_ms: 10})
      eventually(fn -> active() == ["a"] end)
      File.write!(path, toml(["b"]))
      eventually(fn -> active() == ["b"] end)
      stop_supervised!(Watcher)
    end)
  end

  test "there is no status before the first one" do
    :ets.new(Watcher, [:named_table])
    assert Watcher.status() == nil
  end

  test "a version that is still being written is not applied", %{path: path} do
    pid = start(path)

    for names <- [["a"], ["a", "b"], ["a", "b", "c"]] do
      File.write!(path, toml(names))
      check(pid)
      assert active() == []
    end

    check(pid)
    assert active() == ["a", "b", "c"]
  end

  test "a file that can't be used changes nothing, and says why once", %{path: path} do
    File.write!(path, toml(["a", "b"]))
    pid = start(path)
    check(pid)

    for {spoil, message} <- [
          {fn -> File.write!(path, "[[git]]\nname = \"a\"\n") end,
           "`name` and `url` are required"},
          {fn -> File.write!(path, "[[git]") end, "not valid TOML, see line"},
          {fn -> File.write!(path, ~S(x = "\u)) end, "not valid TOML"},
          {fn -> File.write!(path, <<0xFF, 0xFE>>) end, "not UTF-8"},
          {fn -> File.write!(path, ~S(x = "\Us3cret12")) end, "not valid TOML"},
          {fn -> File.write!(path, String.duplicate("#", 1_000_001)) end, "larger than 1 MB"},
          {fn -> File.write!(path, "# [[git]]\n") end, "no sources in the file"},
          {fn -> File.rm!(path) end, "no such file"},
          # What Docker makes of a missing file that is mounted.
          {fn -> File.mkdir!(path) end, "not a file but a directory"}
        ] do
      spoil.()
      log = capture_log(fn -> assert check(pid, 2).error =~ message end)
      assert log =~ message
      assert capture_log(fn -> check(pid, 2) end) == ""
      assert active() == ["a", "b"]
    end

    File.rmdir!(path)
    File.write!(path, toml(["a"]))
    assert %{error: nil} = check(pid, 2)
    assert active() == ["a"]
  end

  test "going back to the applied version clears the error", %{path: path} do
    File.write!(path, toml(["a"]))
    pid = start(path)
    check(pid)
    File.write!(path, "x")
    assert check(pid, 2).error
    File.write!(path, toml(["a"]))
    refute check(pid).error
  end

  test "is tried again when only the database stood in the way", %{path: path} do
    taken =
      Repo.insert!(%Source{
        source_type: :git_repo,
        name: "a",
        identifier: "file:///old",
        active: false
      })

    File.write!(path, toml(["a"]))
    pid = start(path)
    assert check(pid).error =~ "already the mirror slug"

    Repo.delete!(taken)
    refute check(pid).error
    assert active() == ["a"]
  end

  test "an exception of the database is an error like the others", %{path: path} do
    File.write!(path, toml(["a"]))
    pid = start(path)
    Repo.query!("ALTER TABLE sources RENAME TO gone")
    assert check(pid).error == "not written to the database (Postgrex.Error)"
    assert Process.alive?(pid)
  end

  test "no password of a url gets into the log or the status", %{path: path} do
    # Where Ecto logs the values of its queries.
    Logger.configure(level: :debug)
    File.write!(path, toml(["a", "b"], "me:s3cret@"))

    log =
      capture_log(fn ->
        pid = start(path)
        refute check(pid).error
        # "a" is updated and "b" deactivated.
        File.write!(path, toml(["a"], "me:s3cret@") <> "pull_requests = true\n")
        refute check(pid, 2).error
        File.write!(path, toml(["a", "a"], "me:s3cret@") <> "url = \"https://me:s3cret@")
        refute inspect(check(pid, 2)) =~ "s3cret"
        refute inspect(:sys.get_state(pid)) =~ "s3cret"
      end)

    assert log =~ "+ a"
    assert log =~ ~s(UPDATE "sources")
    refute log =~ "s3cret"
  end

  test "the sources page shows why the file is not applied", %{path: path} do
    {:ok, view, _html} = live(build_conn(), "/")
    refute has_element?(view, "#sources-file-error")

    capture_log(fn ->
      File.write!(path, "[[svn]]\n")
      path |> start() |> check()
    end)

    send(view.pid, :refresh)
    assert view |> element("#sources-file-error") |> render() =~ "unknown section(s) svn"
  end

  test "the pages of a source don't show the password of its url" do
    # The second was accepted once.
    for {url, shown} <- [
          {"https://me:s3'cret@github.com/acme/a.git", "https://…@github.com/acme/a.git"},
          {"https://me:s3'cret", "https://…"},
          {"https://me: s3cret", "https://…"}
        ] do
      source = Repo.insert!(%Source{source_type: :git_repo, name: "a", identifier: url})

      for page <- ["/", "/sources/#{source.id}"] do
        {:ok, _view, html} = live(build_conn(), page)
        assert html =~ shown
        refute html =~ "cret"
      end

      Repo.delete!(source)
    end
  end

  test "only what may be a password is hidden in an identifier" do
    shown = &Source.shown_identifier(%{identifier: &1})

    for id <- ~w(https://h/a https://h:8443/a ssh://git@h:22/a file:///srv/a:b.git
                 git://[::1]:22/a drive:me ENG 0A_-),
        do: assert(shown.(id) == String.replace(id, "git@", "…@"))

    # Whatever is between the colon and the end, unless it reads like a port.
    for password <- [
          "s3cret",
          "12'!s",
          "1:s",
          "12)",
          "12\"",
          "1 s",
          " s",
          "123456",
          "1\n/",
          "'/s"
        ],
        do: assert(shown.("https://me:" <> password) == "https://…")

    for url <- [
          "https://m[e:s",
          "https://[me:s",
          "https://[me:s]",
          "https://[me:s]:1/a",
          "https://me n:s/a"
        ] do
      assert shown.(url) == "https://…"
      assert Source.hide_password("fatal: '#{url}/': no") == "fatal: 'https://…"
    end

    assert shown.("https://me:s3'cret@h:1/a") == "https://…@h:1/a"
  end

  test "no mark around the colon gets a password shown" do
    marks = ["", "1", "é", "\n" | String.graphemes(~S{[]:'"()!.,;?#%| })]

    for a <- ["", "["], b <- marks, c <- marks, d <- marks do
      url = "https://#{a}me#{b}:#{c}#{d}s3cret"

      for shown <- [
            Source.shown_identifier(%{identifier: url}),
            Source.hide_password(url),
            Source.hide_password("fatal: '#{url}/': no")
          ],
          do: refute(shown =~ "s3cret", url)
    end
  end

  test "only what may be a password is hidden in a message" do
    for text <- [
          "https://h/a",
          "https://h:8443/a",
          "file:///srv/a:b",
          "git://[::1]:22/a",
          "drive:me",
          "unable to access 'https://h:8443/': timeout",
          "see https://h:1/, 'https://h/a' and https://h:80"
        ],
        do: assert(Source.hide_password(text) == text)

    assert Source.hide_password("'https://me:a\ns3cret@h/a': no\nmore") ==
             "'https://…@h/a': no\nmore"

    for {text, shown} <- [
          {"https://me:s3cret", "https://…"},
          {"https://me:1s3cret/h/a", "https://…"},
          {"https://me:1:s3cret", "https://…"},
          {"https://me:12'cret", "https://…"},
          {"https://me:1234567", "https://…"},
          {"https://me: s3cret", "https://…"},
          {"https://me:12 s3cret", "https://…"},
          {"https://me:12'!s3cret", "https://…"},
          {"fatal: unable to access 'https://me: s3cret/': rejected",
           "fatal: unable to access 'https://…"},
          {"https://h/a and ssh://:s3 cret", "https://h/a and ssh://…"}
        ],
        do: assert(Source.hide_password(text) == shown)
  end

  test "runs only where the ingest work is done, and a file is named" do
    keys = [Oban, :sources_watch, :embedding_serving_start, :reranking_serving_start]
    previous = for key <- keys, do: {key, Application.get_env(:retrieval_node, key)}
    on_exit(fn -> Application.put_all_env(retrieval_node: previous) end)

    Application.put_env(:retrieval_node, :sources_watch, "/config/sources.toml")
    assert Watcher.path() == nil

    Application.put_env(:retrieval_node, Oban, repo: Repo, queues: [repo_sync: 1])
    assert Watcher.path() == "/config/sources.toml"

    Release.disable_background_work()
    assert Watcher.path() == nil

    Application.put_env(:retrieval_node, Oban, repo: Repo, queues: [repo_sync: 1])
    Application.delete_env(:retrieval_node, :sources_watch)
    assert Watcher.path() == nil
  end
end
