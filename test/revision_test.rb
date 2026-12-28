# frozen_string_literal: true

require_relative "test_helper"

class RevisionTest < Minitest::Test
  def setup
    @directory = Dir.mktmpdir("thuban-revision-")
    fixture(@directory) do
      git("init", "-q", "-b", "main")
      git("config", "user.name", "Fixture Author")
      git("config", "user.email", "fixture@example.invalid")
      write("dir/file.txt", "one\n")
      write("kept/same.txt", "same\n")
      commit("First")
      git("switch", "-qc", "side")
      write("side.txt", "side\n")
      commit("Side")
      git("switch", "-q", "main")
      write("dir/file.txt", "two\n")
      commit("Second")
      git("merge", "-q", "--no-ff", "-m", "Merge", "side")
      git("tag", "-a", "-m", "One", "v1")
      git("tag", "-a", "-m", "Nested", "v2", "v1")
    end
    @repository = Thuban::Repository.new(@directory)
  end

  def teardown = FileUtils.remove_entry(@directory)

  def test_resolves_the_expressions_git_resolves
    short = git("rev-parse", "HEAD").strip[0, 9]
    expressions = %w[HEAD @ main heads/main refs/heads/main v1 v2 v2^{} v2^{tag} v2^{commit} HEAD^{tree} HEAD~ HEAD~2 HEAD^2 HEAD^0
      @~1^{tree} side~1 @{1} main@{1} HEAD@{0} HEAD:dir/file.txt HEAD~:dir HEAD~:dir/ HEAD: v2:side.txt] +
      [short, short.upcase, "#{short}~1:dir/file.txt"]
    expected = expressions.to_h { |expression| [expression, git("rev-parse", "--verify", expression).strip] }

    assert_equal(expected, expressions.to_h { |expression| [expression, @repository.rev_parse(expression)] })
    git("gc", "-q", "--prune=now")
    packed = Thuban::Repository.new(@directory)
    assert_equal(expected, expressions.to_h { |expression| [expression, packed.rev_parse(expression)] })
  end

  def test_returns_nil_for_what_does_not_exist
    %w[nope HEAD~9 HEAD^3 HEAD:nope HEAD:dir/file.txt/ HEAD:dir/file.txt/x HEAD^{blob} main@{99} deadbeef ../config].each do |expression|
      assert_nil @repository.rev_parse(expression), expression
    end
  end

  def test_rejects_unsupported_expressions
    ["", "^", "HEAD^{/fix}", "main@{yesterday}", ":file", nil].each do |expression|
      assert_raises(ArgumentError, expression.inspect) { @repository.rev_parse(expression) }
    end
  end

  def test_finds_the_upstream_branch
    git("config", "remote.origin.url", "unused")
    git("config", "remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*")
    git("config", "branch.main.remote", "origin")
    git("config", "branch.main.merge", "refs/heads/main")
    git("update-ref", "refs/remotes/origin/main", "side")

    assert_equal git("rev-parse", "side").strip, @repository.rev_parse("@{u}")
    assert_equal git("rev-parse", "side~1").strip, @repository.rev_parse("main@{upstream}~1")
    assert_nil @repository.rev_parse("side@{u}")
  end

  def test_rejects_an_ambiguous_short_object_id
    oids = {}
    seen = (0..).each do |number|
      content = "blob #{number}\n"
      oid = Thuban::ObjectDatabase.hash("blob", content)
      break [content, oids[oid[0, 4]]] if oids.key?(oid[0, 4])

      oids[oid[0, 4]] = content
    end.map { |content| @repository.write_blob(content) }

    error = assert_raises(ArgumentError) { @repository.rev_parse(seen.first[0, 4]) }
    assert_match(/ambiguous/, error.message)
    assert_equal seen.first, @repository.rev_parse(seen.first[0, 20])
  end

  def test_lists_the_changes_between_two_commits
    write("dir/file.txt", "three\n")
    write("new/日本.txt", "new\n")
    File.unlink(File.join(@directory, "side.txt"))
    git("update-index", "--chmod=+x", "kept/same.txt")
    git("add", "dir", "new", "side.txt")
    git("commit", "-qm", "Third")

    changes = @repository.changes("HEAD~1", "HEAD")
    expected = git("diff-tree", "-r", "-z", "--no-renames", "HEAD~1", "HEAD").force_encoding("UTF-8").split("\0").each_slice(2).map do |meta, path|
      old_mode, new_mode, old_oid, new_oid, status = meta.delete_prefix(":").split
      [path, status, old_mode, new_mode, old_oid, new_oid]
    end
    actual = changes.map do |change|
      [change.path, change.status, *[change.old, change.new].map { |entry| format("%06o", entry&.mode.to_i) },
        *[change.old, change.new].map { |entry| entry&.oid || "0" * 40 }]
    end
    assert_equal expected, actual
    assert_equal %w[dir/file.txt kept/same.txt new/日本.txt side.txt], changes.map(&:path)
    assert_equal %w[M M A D], changes.map(&:status)
    assert_empty @repository.changes("HEAD", "HEAD")
    assert_equal ["A"], @repository.changes(nil, "v1").map(&:status).uniq
    assert_raises(ArgumentError) { @repository.changes("HEAD", "HEAD~99") }
  end

  private

  def commit(message)
    git("add", "-A")
    git("commit", "-qm", message)
  end

  def write(path, contents)
    absolute = File.join(@directory, path)
    FileUtils.mkdir_p(File.dirname(absolute))
    File.binwrite(absolute, contents)
  end

  def git(*arguments)
    output, error, status = Open3.capture3("git", "-C", @directory, *arguments, binmode: true)
    assert status.success?, "git #{arguments.join(' ')}: #{error}"
    output
  end
end
