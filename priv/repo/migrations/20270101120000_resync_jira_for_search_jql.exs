defmodule RetrievalNode.Repo.Migrations.ResyncJiraForSearchJql do
  use Ecto.Migration

  # Jira issues are now rendered as markdown with their type, status and
  # resolution, and earlier syncs only ever read one page of 50. Dropping each
  # Jira source's watermark makes its next `JiraSync` run fetch every resolved
  # issue again; their text changed, so the owner re-applies them.
  def up do
    execute("""
    UPDATE sync_states SET cursor = sync_states.cursor - 'resolutiondate_watermark'
    FROM sources
    WHERE sources.id = sync_states.source_id
      AND sources.source_type = 'jira_project'
    """)
  end

  # The dropped watermarks can't be restored; a re-sync is harmless.
  def down, do: :ok
end
