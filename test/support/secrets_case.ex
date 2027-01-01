defmodule RetrievalNode.SecretsCase do
  @moduledoc """
  For tests that store secrets: an empty data directory of their own, and no
  credentials in the application env. They must be `async: false`.
  """

  use ExUnit.CaseTemplate

  @env_keys [:data_dir, :jira, :google, :github]

  using do
    quote do
      @moduletag :tmp_dir
    end
  end

  @doc "GitHub can't be reached to refresh the App's tokens, until the test ends."
  def github_unreachable do
    previous = Application.fetch_env!(:retrieval_node, :github_oauth_req_options)
    # Not a stub, which the tokens' app-wide owner would have to be allowed to use.
    options = [plug: &Req.Test.transport_error(&1, :timeout)]
    Application.put_env(:retrieval_node, :github_oauth_req_options, options)
    on_exit(fn -> Application.put_env(:retrieval_node, :github_oauth_req_options, previous) end)
  end

  setup %{tmp_dir: dir} do
    previous = Enum.map(@env_keys, &{&1, Application.get_env(:retrieval_node, &1, [])})
    on_exit(fn -> Application.put_all_env(retrieval_node: previous) end)

    data_dir = Path.join(dir, "data")

    Application.put_all_env(
      retrieval_node: [data_dir: data_dir, jira: [], google: [], github: []]
    )

    {:ok, data_dir: data_dir}
  end
end
