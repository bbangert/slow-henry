defmodule RetrievalNode.Ingest.DriveTest do
  use ExUnit.Case, async: true

  alias RetrievalNode.Ingest.Drive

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
end
