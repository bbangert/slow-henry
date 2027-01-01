defmodule RetrievalNode.Secrets do
  @moduledoc """
  Credentials entered or obtained while the app runs, kept in `secrets.toml` in
  the data directory (`RetrievalNode.data_dir/0`). Credentials from the
  environment are configuration (`config/runtime.exs`) and never written here.

      # secrets.toml
      jira_api_token = "..."

  One `name = "value"` per line, in the subset of TOML where a value is also a
  JSON string. Blank lines and comment lines are allowed, but not kept by the next
  change.

  ## Ownership

  This process is the only writer of the file, so changes are applied one after
  the other, and each one (however many names it sets) is a single atomic
  replace. Reads go straight to the file, which is whole at any moment. Nothing
  is cached: no secret stays in the process, and a file the operator replaces is
  picked up by the next read.

  The file has mode 0600. It must be a regular file: a symbolic link in its place
  is neither read nor replaced. A file that can't be read, or holds anything else
  than the lines above (or a name twice), is an error for reads and changes alike, and stays as it
  is until the operator repairs or removes it.
  """

  use GenServer

  @file_name "secrets.toml"
  @header """
  # Credentials stored by Slow Henry, which rewrites this file: only lines of the
  # form name = "value" are kept. Keep it private (mode 0600).
  """
  @name ~S"[a-z][a-z0-9_]*"

  @type reason ::
          :invalid_secret | :not_a_regular_file | :unreadable | :unavailable | File.posix()

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Path of the secrets file."
  @spec path() :: Path.t()
  def path, do: Path.join(RetrievalNode.data_dir(), @file_name)

  @doc "The stored secrets among `names`."
  @spec take([String.t()]) :: {:ok, %{String.t() => String.t()}} | {:error, reason()}
  def take(names) do
    with {:ok, secrets} <- read(), do: {:ok, Map.take(secrets, names)}
  end

  @doc """
  Sets every secret in `changes` at once; nil removes one. `:unavailable`: no answer
  in time, so it may still happen. An error and not an exit, which would take along
  a caller that holds the only copy of a secret.
  """
  @spec put(%{String.t() => String.t() | nil}) :: :ok | {:error, reason()}
  def put(changes) when is_map(changes) do
    # A function, because a failed call puts the message in the caller's exit
    # reason, which is logged: inspecting a function doesn't show what it holds.
    GenServer.call(__MODULE__, {:put, fn -> changes end})
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  @impl true
  def init(nil), do: {:ok, nil}

  @impl true
  def handle_call({:put, changes}, _from, state), do: {:reply, change(changes.()), state}

  defp change(changes) do
    with true <- Enum.all?(changes, &valid?/1) || {:error, :invalid_secret},
         {:ok, secrets} <- read() do
      secrets
      |> Map.merge(changes)
      |> Map.reject(fn {_name, value} -> is_nil(value) end)
      |> write()
    end
  end

  # Anything else would make the whole file unreadable.
  defp valid?({name, value}) do
    is_binary(name) and name =~ ~r/\A#{@name}\z/ and
      (is_nil(value) or (is_binary(value) and String.valid?(value)))
  end

  # sobelow: a fixed file name in the operator's data directory.
  # sobelow_skip ["Traversal.FileModule"]
  defp read do
    with {:ok, %File.Stat{type: :regular}} <- File.lstat(path()),
         {:ok, body} <- File.read(path()) do
      body |> String.split("\n") |> parse(%{})
    else
      {:error, :enoent} -> {:ok, %{}}
      {:ok, %File.Stat{}} -> {:error, :not_a_regular_file}
      {:error, posix} -> {:error, posix}
    end
  end

  # Not the `toml` library: on some malformed input it crashes a process, which
  # logs the rest of the file. The reason here never quotes it either.
  defp parse([], secrets), do: {:ok, secrets}

  defp parse([line | rest], secrets) do
    if line =~ ~r/\A\s*(#.*)?\z/,
      do: parse(rest, secrets),
      else: parse_secret(line, rest, secrets)
  end

  defp parse_secret(line, rest, secrets) do
    with [_, name, json] <- Regex.run(~r/\A\s*(#{@name})\s*=\s*(".*")\s*\z/, line),
         false <- is_map_key(secrets, name),
         {:ok, value} <- Jason.decode(json) do
      parse(rest, Map.put(secrets, name, value))
    else
      _ -> {:error, :unreadable}
    end
  end

  # A JSON string is a TOML one, except that TOML also wants DEL escaped.
  defp line({name, value}),
    do: [name, " = ", value |> Jason.encode!() |> String.replace("\d", "\\u007F"), ?\n]

  # The new file is written in a directory only this user can enter, since a file
  # can't be created with a mode: until its `chmod`, others could open it. Both are
  # new, so no link is followed.
  #
  # sobelow: paths derived from path/0 with fixed names.
  # sobelow_skip ["Traversal.FileModule"]
  defp write(secrets) do
    private = path() <> ".tmp"
    body = [@header | secrets |> Enum.sort() |> Enum.map(&line/1)]

    with :ok <- File.mkdir_p(RetrievalNode.data_dir()),
         # What an interrupted write left behind.
         {:ok, _} <- remove(private),
         :ok <- File.mkdir(private),
         :ok <- File.chmod(private, 0o700) do
      result = replace(Path.join(private, @file_name), body)
      # Also after a failure: what was refused must not stay on disk.
      _ = remove(private)
      result
    end
  end

  # sobelow: same paths as write/1.
  # sobelow_skip ["Traversal.FileModule"]
  defp replace(new, body) do
    with :ok <- File.write(new, body, [:sync]),
         :ok <- File.chmod(new, 0o600),
         do: File.rename(new, path())
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp remove(path) do
    with {:error, posix, _path} <- File.rm_rf(path), do: {:error, posix}
  end
end
