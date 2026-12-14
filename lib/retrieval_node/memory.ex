defmodule RetrievalNode.Memory do
  @moduledoc """
  The shared agent-memory store: six operations over string-keyed argument maps
  exactly as an MCP client sends them. Everyone reads everything; a write is
  attributed to a `RetrievalNode.Memory.Caller`, and only the owning board can
  `forget` a memory.

  Errors are `{:error, reason}` with reason `:invalid`, `:too_large`,
  `:not_found`, `:reserved_kind`, `:secret_rejected` or
  `{:invalid_argument, name}`. Recall is keyword-only for now.
  """
  import Ecto.Query

  alias RetrievalNode.Memory.{
    Caller,
    Capture,
    Entry,
    JournalEntry,
    Limits,
    MemoryTask,
    Query,
    Scrub
  }

  alias RetrievalNode.Repo

  @doc "Stores a memory. The embedding is filled in later, so `embedded` is false."
  def remember(%Caller{} = caller, args) do
    with {:ok, kind} <- Limits.kind(args),
         {:ok, scope} <- Limits.name(args, "scope", :optional),
         {:ok, text} <- Limits.text(args, "text", :required),
         {:ok, refs} <- Limits.refs(args),
         {:ok, text} <- Scrub.text(text) do
      {:ok, entry} =
        Repo.insert(%Entry{
          kind: kind,
          scope: scope,
          text: text,
          refs: refs,
          board: caller.board,
          source_task: caller.task
        })

      {:ok, %{id: entry.id, created_at: entry.created_at, embedded: false}}
    end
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
    with {:ok, task} <- Limits.name(args, "task", :required),
         {:ok, entry} <- Limits.text(args, "entry", :required),
         {:ok, summary} <- Limits.text(args, "summary", :optional),
         {:ok, entry} <- Scrub.text(entry),
         {:ok, summary} <- scrub_optional(summary) do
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
  Appends a note to a device's notes (per board). The append and the size check
  are one statement, so concurrent appends cannot lose notes or overshoot the cap.
  """
  def device_note(%Caller{} = caller, args) do
    with {:ok, device_id} <- Limits.name(args, "device_id", :required),
         {:ok, text} <- Limits.text(args, "text", :required),
         {:ok, text} <- Scrub.text(text) do
      # DO UPDATE ... WHERE false returns no row; a plain insert always does.
      case Repo.query!(
             """
             INSERT INTO memory_devices AS d (board, id, notes, updated_at)
             VALUES ($1, $2, $3, now())
             ON CONFLICT (board, id) DO UPDATE
               SET notes = d.notes || E'\\n' || EXCLUDED.notes, updated_at = now()
               WHERE octet_length(d.notes) + 1 + octet_length(EXCLUDED.notes) <= $4
             RETURNING id, updated_at
             """,
             [caller.board, device_id, text, Limits.max_text_bytes()]
           ) do
        %{rows: [[id, updated_at]]} -> {:ok, %{id: id, updated_at: updated_at}}
        %{rows: []} -> {:error, :too_large}
      end
    end
  end

  @doc "Registers a captured file; linked to a task only when the caller has one."
  def capture_register(%Caller{} = caller, args) do
    with {:ok, path} <- Limits.path(args),
         {:ok, meta} <- Limits.meta(args) do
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
         {:ok, reason} <- Limits.text(args, "reason", :required),
         {:ok, reason} <- Scrub.text(reason) do
      Repo.transaction(fn -> do_forget(caller, id, replaced_by, reason) end)
    end
  end

  defp do_forget(caller, id, replaced_by, reason) do
    target = Repo.one(live(from e in Entry, where: e.id == ^id and e.board == ^caller.board))

    if is_nil(target) or (replaced_by && !replacement_live?(replaced_by)),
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

    # Conditional on still being live: a concurrent forget that committed first
    # leaves 0 rows here, and the rollback discards this tombstone.
    {count, _} =
      Repo.update_all(
        live(from e in Entry, where: e.id == ^id and e.board == ^caller.board),
        set: [superseded_by: superseded_by]
      )

    if count == 0, do: Repo.rollback(:not_found)

    %{id: id, tombstone: tombstone.id, superseded_by: superseded_by}
  end

  defp live(query), do: where(query, [e], is_nil(e.superseded_by) and e.kind != "tombstone")

  defp replacement_live?(id), do: Repo.exists?(live(from e in Entry, where: e.id == ^id))

  defp scrub_optional(nil), do: {:ok, nil}
  defp scrub_optional(text), do: Scrub.text(text)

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
