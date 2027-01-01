defmodule RetrievalNode.Ingest.PathFilterTest do
  use ExUnit.Case, async: true

  alias RetrievalNode.Ingest.PathFilter

  defp excluded?(patterns, path),
    do: patterns |> PathFilter.compile() |> PathFilter.excluded?(path)

  test "a directory's contents except one subdirectory" do
    patterns = ["homeassistant/components/*", "!homeassistant/components/cloud"]

    assert excluded?(patterns, "homeassistant/components/hue/light.py")
    assert excluded?(patterns, "homeassistant/components/zha/core/device.py")
    refute excluded?(patterns, "homeassistant/components/cloud/http_api.py")
    refute excluded?(patterns, "homeassistant/core.py")
    # Anchored at the root, and `*` needs the whole segment before it.
    refute excluded?(patterns, "tests/homeassistant/components/hue/light.py")
    refute excluded?(patterns, "homeassistant/components_extra/x.py")
  end

  test "wildcards" do
    for {pattern, yes, no} <- [
          {"*.md", ["a.md", "a.md/b"], ["docs/a.md", "a.mdx"]},
          {"docs/v?/*.md", ["docs/v2/a.md", "docs/vé/a.md"], ["docs/v10/a.md", "docs/v/a.md"]},
          {"**/fixtures", ["fixtures/a", "test/a/fixtures/b"], ["my_fixtures/a", "fixtures2"]},
          {"docs/**/img", ["docs/img", "docs/a/b/img/c.png"], ["docs/image", "img"]},
          {"docs/**", ["docs/a", "docs/a/b"], ["docs2/a", "docs"]},
          {"**", ["a", "a/b"], []},
          {"**/**/x", ["x", "a/x", "a/b/x"], ["ax"]},
          # Only a whole `**` segment crosses directories.
          {"docs**/a.md", ["docs/a.md", "docs2/a.md"], ["docsa.md", "docs/b/a.md"]},
          {"docs/**.md", ["docs/a.md"], ["docs/b/a.md", "docs/a.txt"]},
          {"a**b", ["ab", "axb"], ["a/b"]},
          {"/vendor/", ["vendor/a", "vendor"], ["vendors/a", "lib/vendor/a"]},
          # Anything else is literal.
          {"a+b(c)/[x].", ["a+b(c)/[x]./f"], ["aab(c)/[x]./f", "a+b(c)/x./f"]}
        ] do
      for path <- yes, do: assert(excluded?([pattern], path), "#{pattern} should match #{path}")
      for path <- no, do: refute(excluded?([pattern], path), "#{pattern} matched #{path}")
    end
  end

  test "the last matching pattern wins" do
    patterns = ["docs", "!docs/adr", "docs/adr/drafts"]

    assert excluded?(patterns, "docs/guide.md")
    refute excluded?(patterns, "docs/adr/0001.md")
    assert excluded?(patterns, "docs/adr/drafts/x.md")
  end

  test "no patterns exclude nothing" do
    refute excluded?([], "anything")
  end
end
