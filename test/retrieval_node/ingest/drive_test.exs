defmodule RetrievalNode.Ingest.DriveTest do
  use ExUnit.Case, async: true

  alias RetrievalNode.Ingest.{Drive, DrivePolicy}

  describe "strip_images/1" do
    test "replaces inlined images by their alt text, in both forms" do
      markdown = """
      # Title

      Before ![A diagram][image1] after ![][image2].
      Inline ![chart](data:image/png;base64,iVBORw0KGgo=) here.

      [image1]: <data:image/png;base64,iVBORw0KGgo=>

      [image2]: data:image/jpeg;base64,/9j/4AAQ
      """

      assert Drive.strip_images(markdown) == """
             # Title

             Before A diagram after .
             Inline chart here.


             """
    end

    test "takes any alt text" do
      for alt <- ["a \\[b\\] c", "a [b] c", "a\nb", "a\\\\"] do
        assert Drive.strip_images("x ![#{alt}](data:image/png;base64,iVBO=) y") == "x #{alt} y"

        assert Drive.strip_images("x ![#{alt}][i] y\n\n[i]: <data:image/png;base64,iVBO=>\n") ==
                 "x #{alt} y\n\n"
      end

      # An unclosed one doesn't reach into the next paragraph.
      text = "x ![a\n\nb](data:image/png;base64,iVBO=)"
      assert Drive.strip_images(text) == text
    end

    test "leaves everything else alone" do
      markdown = """
      ![logo](https://example.com/a.png) and ![kept][ref] and [a link][ref] and arr[image1].
      [ref]: https://example.com/b.png
      The text [image1]: data:image/png isn't a definition.
      [^1]: data: see the finance export
      """

      assert Drive.strip_images(markdown) == markdown
    end

    test "copes with an image as large as an export can be" do
      image = String.duplicate("iVBORw0K", 1_250_000)

      assert Drive.strip_images("a ![x][i]\n\n[i]: <data:image/png;base64,#{image}>\n") ==
               "a x\n\n"

      assert Drive.strip_images("a ![x](data:image/png;base64,#{image}) b") == "a x b"
    end
  end

  test "refused?/1: the object's fault, not Drive's or the credentials'" do
    for status <- [400, 403, 404], do: assert(Drive.refused?({:drive_http, status, ""}))
    for status <- [401, 408, 500, 503], do: refute(Drive.refused?({:drive_http, status, ""}))
    refute Drive.refused?(%Req.TransportError{reason: :timeout})
    refute Drive.refused?({:drive_forbidden, "insufficientPermissions"})
  end

  describe "DrivePolicy" do
    defp file(attrs) do
      Map.merge(
        %{
          mime_type: "application/vnd.google-apps.document",
          trashed: false,
          owned_by_me: false,
          shared_with_me: false,
          drive_id: nil,
          parents: [],
          labels: nil
        },
        attrs
      )
    end

    test "the scope doesn't depend on order or on spelled-out defaults" do
      assert DrivePolicy.scope(%{"my_drive" => true, "include" => ["b", "a"]}) ==
               DrivePolicy.scope(%{
                 "my_drive" => true,
                 "shared_with_me" => false,
                 "include" => ["a", "b"]
               })

      assert DrivePolicy.scope(%{}) == nil
      assert DrivePolicy.scope(nil) == nil
    end

    test "label filters not resolved to ids are never taken for no label" do
      filter = %{"label" => "Classification", "values" => ["Public"], "unlabeled" => true}
      scope = DrivePolicy.scope(%{"my_drive" => true, "include_labels" => [filter]})
      file = file(%{owned_by_me: true, labels: %{}})

      assert_raise FunctionClauseError, fn ->
        DrivePolicy.indexable(file, scope, %{}, fn _, _ -> {:ok, []} end)
      end

      plain = DrivePolicy.scope(%{"my_drive" => true})
      assert plain == DrivePolicy.scope(%{"my_drive" => true, "include_labels" => []})
      refute is_map_key(plain, "labels")
    end

    test "looks each folder up once, ends on a loop, and passes a failure on" do
      scope = DrivePolicy.scope(%{"my_drive" => false, "include" => ["top"]})
      tree = %{"a" => ["b"], "b" => ["top"], "x" => ["y"], "y" => ["x"]}
      fetch = fn id, _known -> {:ok, Map.fetch!(tree, id)} end

      assert {:ok, true, known} =
               DrivePolicy.indexable(file(%{parents: ["a"]}), scope, %{}, fetch)

      assert known == %{"a" => ["b"], "b" => ["top"]}
      raises = fn _, _ -> raise "looked up again" end
      assert {:ok, true, _} = DrivePolicy.indexable(file(%{parents: ["a"]}), scope, known, raises)
      assert {:ok, false, _} = DrivePolicy.indexable(file(%{parents: ["x"]}), scope, known, fetch)

      # Cut short, it can go on from what it learned.
      limited = fn id, known -> if known == %{}, do: {:ok, [id <> "x"]}, else: {:snooze, 5} end

      assert {:stop, {:snooze, 5}, %{"x" => ["xx"]}} =
               DrivePolicy.indexable(file(%{parents: ["x"]}), scope, %{}, limited)
    end
  end
end
