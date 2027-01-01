defmodule RetrievalNode do
  @moduledoc """
  RetrievalNode keeps the contexts that define your domain
  and business logic.

  Contexts are also responsible for managing your data, regardless
  if it comes from the database, an external API or others.
  """

  @doc """
  Absolute path of the directory for what the app writes itself
  (`RetrievalNode.Secrets`): `DATA_DIR`, by default `./data` in dev and
  `/var/lib/retrieval_node` in a release.
  """
  @spec data_dir() :: Path.t()
  def data_dir, do: :retrieval_node |> Application.fetch_env!(:data_dir) |> Path.expand()
end
