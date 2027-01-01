defmodule RetrievalNode.SecretsTest do
  use RetrievalNode.SecretsCase, async: false

  alias RetrievalNode.Secrets

  test "nothing is stored before the first write, and reading creates nothing", %{data_dir: dir} do
    assert Secrets.take(["token"]) == {:ok, %{}}
    refute File.exists?(dir)
  end

  test "sets, replaces and removes several secrets at once", %{data_dir: dir} do
    assert :ok = Secrets.put(%{"a" => "1", "b" => "2"})
    assert :ok = Secrets.put(%{"a" => nil, "b" => "3", "c" => "4", "unknown" => nil})

    assert Secrets.take(~w(a b c)) == {:ok, %{"b" => "3", "c" => "4"}}
    assert Secrets.take(["b"]) == {:ok, %{"b" => "3"}}
    assert File.ls!(dir) == ["secrets.toml"]
    assert Secrets.path() == Path.join(dir, "secrets.toml")
  end

  test "the file is private, also when it replaces one that wasn't" do
    :ok = Secrets.put(%{"a" => "1"})
    assert mode(Secrets.path()) == 0o600

    File.chmod!(Secrets.path(), 0o644)
    :ok = Secrets.put(%{"a" => "2"})
    assert mode(Secrets.path()) == 0o600
  end

  test "any valid string round-trips" do
    for value <- [
          "",
          ~s(a "quoted" \\ back\\slash 'single' # hash),
          "é 日本 \u{1F600}",
          ~S(\n A """),
          to_string(Enum.to_list(0..127))
        ] do
      assert :ok = Secrets.put(%{"value" => value, "other" => "x"})
      assert Secrets.take(["value", "other"]) == {:ok, %{"value" => value, "other" => "x"}}
      # Still TOML.
      assert {:ok, %{"value" => ^value}} = Toml.decode(File.read!(Secrets.path()))
    end
  end

  test "what would corrupt the file is refused, and nothing of the change is kept" do
    :ok = Secrets.put(%{"kept" => "1"})

    for bad <- [
          %{"Bad Key" => "x"},
          %{"a = \"b\"\nc" => "x"},
          %{"a\n" => "x"},
          %{"a" => <<255>>},
          %{"a" => 1}
        ] do
      assert {:error, :invalid_secret} = Secrets.put(Map.put(bad, "new", "x"))
    end

    assert Secrets.take(["kept", "new"]) == {:ok, %{"kept" => "1"}}
  end

  test "an operator may edit the file: comments, blank lines, spacing and CRLF", %{data_dir: dir} do
    File.mkdir_p!(dir)
    File.write!(Secrets.path(), "# caf\xE9\r\n\r\n  a=\"1\"  \r\nb  =  \"2 # not a comment\"")

    assert Secrets.take(~w(a b)) == {:ok, %{"a" => "1", "b" => "2 # not a comment"}}
  end

  # Writing would drop what isn't understood. The malformed ones also crash or
  # confuse the `toml` library.
  test "a file holding anything else is refused and left alone", %{data_dir: dir} do
    File.mkdir_p!(dir)

    for content <- [
          "a = s3cret",
          ~s(a = "s3cret),
          ~s(a = "s3cret" "b"),
          ~s("my key" = "s3cret"),
          ~s(a.b = "s3cret"),
          "a = 1",
          ~s(a = "first"\na = "s3cret"),
          "[table]\na = \"s3cret\"",
          ~S(a = "s3cret\Uzz"),
          ~S(a = "s3cret\u),
          "a = \"\xE9\"",
          "\uFEFFa = \"s3cret\"",
          <<0xFF, 0xFE, "a\0">>
        ] do
      File.write!(Secrets.path(), content)

      assert {:error, :unreadable} = Secrets.take(["a"])
      assert {:error, :unreadable} = Secrets.put(%{"b" => "1"})
      assert File.read!(Secrets.path()) == content
    end
  end

  test "a link in place of the file is neither followed nor replaced", %{data_dir: dir} do
    target = Path.join(Path.dirname(dir), "elsewhere.toml")
    File.write!(target, ~s(a = "outside"))
    File.mkdir_p!(dir)
    File.ln_s!(target, Secrets.path())

    assert {:error, :not_a_regular_file} = Secrets.take(["a"])
    assert {:error, :not_a_regular_file} = Secrets.put(%{"a" => "1"})
    assert File.read!(target) == ~s(a = "outside")
  end

  test "what an interrupted write left is replaced, even a link", %{data_dir: dir} do
    target = Path.join(Path.dirname(dir), "elsewhere")
    File.write!(target, "untouched")
    File.mkdir_p!(dir)
    File.ln_s!(target, Secrets.path() <> ".tmp")

    assert :ok = Secrets.put(%{"a" => "1"})
    assert File.read!(target) == "untouched"
    assert File.ls!(dir) == ["secrets.toml"]
  end

  test "a failed write is an error and keeps what was stored", %{data_dir: dir} do
    :ok = Secrets.put(%{"a" => "1"})
    File.chmod!(dir, 0o500)
    on_exit(fn -> File.chmod!(dir, 0o700) end)

    assert {:error, :eacces} = Secrets.put(%{"a" => "2"})
    assert Secrets.take(["a"]) == {:ok, %{"a" => "1"}}
  end

  # A data directory so deep that the temporary directory fits in the system's
  # 4096 byte path limit, but not the file in it.
  test "what couldn't be stored isn't left on disk", %{data_dir: dir} do
    deep = deepen(dir, 4072)
    assert byte_size(deep) == 4072
    Application.put_env(:retrieval_node, :data_dir, deep)

    assert {:error, :enametoolong} = Secrets.put(%{"a" => "s3cret"})
    assert File.ls!(deep) == []
  end

  test "a data directory that can't be created is an error", %{data_dir: dir} do
    File.write!(dir, "a file, not a directory")
    assert {:error, :enotdir} = Secrets.put(%{"a" => "1"})
  end

  test "changes made at the same time are all kept" do
    1..20
    |> Task.async_stream(&Secrets.put(%{"k#{&1}" => "#{&1}"}))
    |> Enum.each(&assert &1 == {:ok, :ok})

    assert {:ok, secrets} = Secrets.take(for i <- 1..20, do: "k#{i}")
    assert map_size(secrets) == 20
  end

  test "a lost writer is an error, and nothing shows a secret" do
    :ok = Secrets.put(%{"a" => "s3cret"})
    refute inspect(:sys.get_status(Secrets)) =~ "s3cret"

    pid = Process.whereis(Secrets)
    :ok = :sys.suspend(Secrets)
    task = Task.async(fn -> Secrets.put(%{"a" => "s3cret"}) end)
    {:messages, [message]} = wait_for_message(pid)
    refute inspect(message) =~ "s3cret"

    # Its supervisor starts another one.
    Process.exit(pid, :kill)
    assert Task.await(task) == {:error, :unavailable}
    wait_for_start(pid)
  end

  defp wait_for_start(old) do
    case Process.whereis(Secrets) do
      pid when pid in [nil, old] -> wait_for_start(old)
      _new -> :ok
    end
  end

  # Appends directories of at most 200 bytes each, whatever the length of `dir`.
  defp deepen(dir, size) when size - byte_size(dir) < 200,
    do: dir <> "/" <> String.duplicate("d", size - byte_size(dir) - 1)

  defp deepen(dir, size), do: deepen(dir <> "/" <> String.duplicate("d", 99), size)

  defp wait_for_message(pid) do
    case Process.info(pid, :messages) do
      {:messages, []} -> wait_for_message(pid)
      messages -> messages
    end
  end

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)
end
