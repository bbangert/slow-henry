defmodule RetrievalNode.SecretsCase do
  @moduledoc """
  For tests that store secrets: an empty data directory of their own, and no
  credentials in the application env. They must be `async: false`.
  """

  use ExUnit.CaseTemplate

  @env_keys [:data_dir, :jira, :google]

  using do
    quote do
      @moduletag :tmp_dir
    end
  end

  setup %{tmp_dir: dir} do
    previous = Enum.map(@env_keys, &{&1, Application.get_env(:retrieval_node, &1, [])})
    on_exit(fn -> Application.put_all_env(retrieval_node: previous) end)

    data_dir = Path.join(dir, "data")
    Application.put_all_env(retrieval_node: [data_dir: data_dir, jira: [], google: []])
    {:ok, data_dir: data_dir}
  end
end
