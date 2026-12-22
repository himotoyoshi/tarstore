require_relative "../helper"
require "stringio"

#
# list PATH and cat PATH: the files as the store shows them, in a tar or
# not, by the same path.
#
class TestStorePathsInCLI < TarStoreTest

  # images/2020/11 packed and pruned, with one file come later; 2020/12 not packed
  def make_images (store: false)
    images = File.join(@dir, "images")
    write_file(File.join(images, "2020/11/01/a.png"), "a")
    write_file(File.join(images, "2020/11/01/b.png"), "b")
    TarStore.pack(File.join(images, "2020/11"))
    TarStore.prune(File.join(images, "2020/11"))
    write_file(File.join(images, "2020/11/01/b.png"), "b, newer")
    write_file(File.join(images, "2020/12/01/c.png"), "c")
    File.binwrite(File.join(images, "tarstore.yml"), "depth: 2\n") if store
    return images
  end

  def test_ls_and_cat_a_path_without_a_store
    images = make_images
    status, out, err = tarstore("list", File.join(images, "2020/11"))
    assert_equal [0, ""], [status, err]
    assert_equal ["01/a.png", "01/b.png"].map { |name| File.join(images, "2020/11", name) + "\n" }.join, out

    status, out, err = tarstore("list", File.join(images, "2020"))
    assert_equal [0, ""], [status, err]
    assert_equal ["11/01/a.png", "11/01/b.png", "12/01/c.png"].map { |name| File.join(images, "2020", name) + "\n" }.join,
                 out

    assert_equal [0, "a", ""], tarstore("cat", File.join(images, "2020/11/01/a.png"))
    assert_equal [0, "b, newer", ""], tarstore("cat", File.join(images, "2020/11/01/b.png"))
    assert_equal [0, "c", ""], tarstore("cat", File.join(images, "2020/12/01/c.png"))
  end

  def test_ls_and_cat_a_path_in_a_store
    images = make_images(store: true)
    status, out, err = tarstore("list", images)
    assert_equal [0, ""], [status, err]
    assert_equal ["2020/11/01/a.png", "2020/11/01/b.png", "2020/12/01/c.png"].map { |name|
      File.join(images, name) + "\n"
    }.join, out

    status, out, = tarstore("list", "-l", File.join(images, "2020/11/01/b.png"))
    assert_equal 0, status
    assert_match(/\A {4}\s*8 \S+ \S+ #{Regexp.escape(File.join(images, "2020/11/01/b.png"))}\n\z/, out)

    assert_equal [0, "a", ""], tarstore("cat", File.join(images, "2020/11/01/a.png"))
    assert_equal [0, "b, newer", ""], tarstore("cat", File.join(images, "2020/11/01/b.png"))
  end

  # list -0 PATH gives the paths cat PATH takes, whatever bytes they hold
  def test_ls_null_a_path_in_a_store
    images = make_images(store: true)
    write_file(File.join(images, "2020/12/01/new\nline\\n.png"), "d")
    status, out, err = tarstore("list", "-0", File.join(images, "2020/12"))
    assert_equal [0, ""], [status, err]
    paths = out.b.split("\0")
    assert_equal ["01/c.png", "01/new\nline\\n.png"].map { |name| File.join(images, "2020/12", name).b }, paths
    assert_equal [0, "c", ""], tarstore("cat", paths[0])
    assert_equal [0, "d", ""], tarstore("cat", paths[1])
  end

  def test_the_store_does_not_show_its_own_files
    images = make_images(store: true)
    _, out, = tarstore("list", images)
    refute_match(/\.tar|tarstore\.yml|\.idx/, out)
  end

  def test_what_is_not_a_file
    images = make_images
    status, out, err = tarstore("cat", File.join(images, "2020/11"))
    assert_equal [1, ""], [status, out]
    assert_match(/is a directory/, err)

    status, out, err = tarstore("list", File.join(images, "2020/nothing"))
    assert_equal [1, ""], [status, out]
    assert_match(/no such file or directory/, err)

    missing = File.join(images, "2020/11/01/nothing.png")
    status, _, err = tarstore("cat", missing)
    assert_equal 1, status
    # the path as it was given, as list says it
    assert_equal "tarstore: no such file: #{missing}\n", err
  end

  def test_a_prefix_and_depth_go_with_their_own_forms
    images = make_images
    status, _, err = tarstore("list", File.join(images, "2020/11"), "01/")
    assert_equal 2, status
    assert_match(/a prefix only with a tar/, err)

    status, _, err = tarstore("list", "--depth", "1", File.join(images, "2020/11.tar"))
    assert_equal 2, status
    assert_match(/--depth goes with a path/, err)

    status, out, = tarstore("list", File.join(images, "2020/11.tar"))
    assert_equal [0, "11/01/a.png\n11/01/b.png\n"], [status, out]
  end

end
