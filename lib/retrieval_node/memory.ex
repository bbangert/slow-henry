defmodule RetrievalNode.Memory do
  @moduledoc """
  The shared agent-memory store: six operations over string-keyed argument maps
  exactly as an MCP client sends them. Everyone reads everything; a write is
  attributed to a `RetrievalNode.Memory.Caller`, and only the owning board can
  `forget` a memory.

  Errors are `{:error, reason}` with reason `:invalid`, `:too_large`,
  `:not_found`, `:reserved_kind`, `:secret_rejected` or
  `{:invalid_argument, name}`. Recall fuses keyword and vector matches; a memory
  has no vector until its `EmbedWorker` job has run.

  Every caller-supplied string that is stored goes through `RetrievalNode.Memory.Scrub`
  via the `stored_*` helpers; operations never read validated values directly.
  """
  import Ecto.Query

  alias RetrievalNode.Memory.{
    Caller,
    Capture,
    EmbedWorker,
    Entry,
    JournalEntry,
    Limits,
    MemoryTask,
    Query,
    Scrub
  }

  alias RetrievalNode.Repo

  @doc """
  Stores a memory and, in the same transaction, the job that embeds it. The
  embedding is filled in asynchronously, so `embedded` is always false here.
  """
  def remember(%Caller{} = caller, args) do
    with {:ok, kind} <- stored_kind(args),
         {:ok, scope} <- stored_name(args, "scope", :optional),
         {:ok, text} <- stored_text(args, "text", :required),
         {:ok, refs} <- stored_json(Limits.refs(args)) do
      {:ok, entry} =
        Repo.transaction(fn ->
          entry =
            Repo.insert!(%Entry{
              kind: kind,
              scope: scope,
              text: text,
              refs: refs,
              board: caller.board,
              source_task: caller.task
            })

          Oban.insert!(EmbedWorker.new(%{"id" => entry.id}))
          entry
        end)

      {:ok, %{id: entry.id, created_at: entry.created_at, embedded: false}}
    end
  end

  @doc """
  Enqueues an embed job for every live memory that has no vector yet; returns
  how many jobs were newly inserted. Safe to repeat: jobs are unique per id
  (Oban's OSS `insert_all` ignores uniqueness, hence one insert per row).
  """
  @spec enqueue_missing_embeddings() :: non_neg_integer()
  def enqueue_missing_embeddings do
    from(e in Entry,
      where: is_nil(e.superseded_by) and e.kind != "tombstone" and is_nil(e.embedding),
      order_by: e.id,
      select: e.id
    )
    |> Repo.all()
    |> Enum.count(fn id ->
      {:ok, job} = Oban.insert(EmbedWorker.new(%{"id" => id}))
      not job.conflict?
    end)
  end

  @doc "Best matches for a query across all boards, best first."
  def recall(args) do
    with {:ok, query} <- Limits.query(args),
         {:ok, scope} <- Limits.name(args, "scope", :optional),
         {:ok, k} <- Limits.k(args) do
      {:ok, Query.search(query, scope, k)}
    end
  end

  @doc "Appends an entry to the journal of the named task on the caller's board."
  def journal(%Caller{} = caller, args) do
    with {:ok, task} <- stored_name(args, "task", :required),
         {:ok, entry} <- stored_text(args, "entry", :required),
         {:ok, summary} <- stored_text(args, "summary", :optional) do
      {:ok, result} =
        Repo.transaction(fn ->
          task_row = upsert_task(caller.board, task, summary)

          Repo.insert!(%JournalEntry{
            task_id: task_row.id,
            entry: entry,
            source_task: caller.task
          })
        end)

      {:ok, %{id: result.id, task_id: result.task_id, at: result.at}}
    end
  end

  @doc """
  Appends a note to a device's notes (per board). The row is locked for the
  append, and the scrub and size check run on the combined notes, so neither
  concurrent appends nor a secret split across notes can slip through.
  """
  def device_note(%Caller{} = caller, args) do
    with {:ok, device_id} <- stored_name(args, "device_id", :required),
         {:ok, text} <- stored_text(args, "text", :required) do
      Repo.transaction(fn -> append_note(caller.board, device_id, text) end)
    end
  end

  defp append_note(board, id, text) do
    case Repo.query!(
           "SELECT notes FROM memory_devices WHERE board = $1 AND id = $2 FOR UPDATE",
           [board, id]
         ) do
      %{rows: [[notes]]} ->
        case Scrub.text(notes <> "\n" <> text) do
          {:ok, combined} ->
            %{rows: [[updated_at]]} =
              Repo.query!(
                """
                UPDATE memory_devices SET notes = $3, updated_at = now()
                WHERE board = $1 AND id = $2 RETURNING updated_at
                """,
                [board, id, combined]
              )

            %{id: id, updated_at: updated_at}

          {:error, reason} ->
            Repo.rollback(reason)
        end

      %{rows: []} ->
        case Repo.query!(
               """
               INSERT INTO memory_devices (board, id, notes, updated_at)
               VALUES ($1, $2, $3, now())
               ON CONFLICT (board, id) DO NOTHING RETURNING updated_at
               """,
               [board, id, text]
             ) do
          %{rows: [[updated_at]]} -> %{id: id, updated_at: updated_at}
          # A concurrent insert won; the row exists now, so the next pass locks it.
          %{rows: []} -> append_note(board, id, text)
        end
    end
  end

  @doc "Registers a captured file; linked to a task only when the caller has one."
  def capture_register(%Caller{} = caller, args) do
    with {:ok, path} <- stored_path(args),
         {:ok, meta} <- stored_json(Limits.meta(args)) do
      {:ok, capture} =
        Repo.transaction(fn ->
          task_id = caller.task && upsert_task(caller.board, caller.task, nil).id
          Repo.insert!(%Capture{path: path, meta: meta, task_id: task_id, board: caller.board})
        end)

      {:ok, %{id: capture.id, created_at: capture.created_at}}
    end
  end

  @doc """
  Hides one of the caller's board's memories from recall, leaving a tombstone.
  A memory of another board is reported as `:not_found`.
  """
  def forget(%Caller{} = caller, args) do
    with {:ok, id, replaced_by} <- Limits.forget_ids(args),
         {:ok, reason} <- stored_text(args, "reason", :required) do
      Repo.transaction(fn -> do_forget(caller, id, replaced_by, reason) end)
    end
  end

  # Both rows are locked in id order before liveness is checked, so competing
  # forgets (including A->B against B->A) serialize instead of racing.
  defp do_forget(caller, id, replaced_by, reason) do
    ids = Enum.reject([id, replaced_by], &is_nil/1)

    locked =
      from(e in Entry, where: e.id in ^ids, order_by: e.id, lock: "FOR UPDATE")
      |> Repo.all()
      |> Map.new(&{&1.id, &1})

    target = locked[id]

    unless target && target.board == caller.board && live?(target) &&
             (is_nil(replaced_by) || (locked[replaced_by] && live?(locked[replaced_by]))),
           do: Repo.rollback(:not_found)

    tombstone =
      Repo.insert!(%Entry{
        kind: "tombstone",
        scope: target.scope,
        text: reason,
        refs: [id],
        board: caller.board,
        source_task: caller.task
      })

    superseded_by = replaced_by || tombstone.id
    Repo.update_all(from(e in Entry, where: e.id == ^id), set: [superseded_by: superseded_by])

    %{id: id, tombstone: tombstone.id, superseded_by: superseded_by}
  end

  defp live?(entry), do: is_nil(entry.superseded_by) and entry.kind != "tombstone"

  # Validated-and-scrubbed values: an operation reads stored fields only through these.
  defp stored_name(args, key, presence),
    do: args |> Limits.name(key, presence) |> stored(&Scrub.identifier/1)

  defp stored_path(args), do: args |> Limits.path() |> stored(&Scrub.identifier/1)
  defp stored_kind(args), do: args |> Limits.kind() |> stored(&Scrub.identifier/1)

  defp stored_text(args, key, presence),
    do: args |> Limits.text(key, presence) |> stored(&Scrub.text/1)

  defp stored_json(validated), do: stored(validated, &Scrub.json/1)

  defp stored({:ok, value}, scrub), do: scrub.(value)
  defp stored({:error, _} = error, _scrub), do: error

  # Upserts on (board, name); a summary also finishes the task. Without one the
  # no-op SET exists only so RETURNING yields the existing row.
  defp upsert_task(board, name, summary) do
    set =
      if summary,
        do: [summary: summary, finished_at: DateTime.utc_now()],
        else: [name: name]

    Repo.insert!(
      %MemoryTask{board: board, name: name, summary: summary, finished_at: finished(summary)},
      on_conflict: [set: set],
      conflict_target: [:board, :name]
    )
  end

  defp finished(nil), do: nil
  defp finished(_summary), do: DateTime.utc_now()
end
