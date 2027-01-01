# Excluded by default:
#   * :integration — loads the embedding/reranking models + EXLA (slow, large
#     downloads). Run with `mix test --include integration`.
#   * :tree_sitter — real tree-sitter parsing: loads the NIF and needs the
#     grammars in its on-disk cache (`mix rn.grammars.prefetch`). CI prefetches
#     and runs these; locally run `mix test --include tree_sitter`.
#
# The timeout is the default of assert_receive and of LiveView's render_async: 100 ms
# is too tight for a slow CI runner, and a longer one only slows down failures.
ExUnit.start(exclude: [:integration, :tree_sitter], assert_receive_timeout: 5_000)
Ecto.Adapters.SQL.Sandbox.mode(RetrievalNode.Repo, :manual)
