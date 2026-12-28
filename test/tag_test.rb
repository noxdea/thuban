# frozen_string_literal: true

require_relative "test_helper"

class TagTest < Minitest::Test
  def setup
    @directory = Dir.mktmpdir("thuban-tag-")
    fixture(@directory) do
      git("init", "-q", "-b", "main")
      git("config", "user.name", "Fixture Author")
      git("config", "user.email", "fixture@example.invalid")
      2.times { |number| git("commit", "-q", "--allow-empty", "-m", "Commit #{number}") }
    end
    @repository = Thuban::Repository.new(@directory)
    @tagger = Thuban::Signature.new(name: "Tagger", email: "tagger@example.invalid", time: 1_700_000_000, offset: "+0900")
  end

  def teardown = FileUtils.remove_entry(@directory)

  def test_creates_the_tags_that_git_creates
    git("tag", "light", "HEAD~1")
    annotated = {"GIT_COMMITTER_NAME" => "Tagger", "GIT_COMMITTER_EMAIL" => "tagger@example.invalid", "GIT_COMMITTER_DATE" => "@1700000000 +0900"}
    git("tag", "-a", "-m", "Résumé", "v1", environment: annotated)
    expected = git("show-ref", "--tags", "-d")
    git("tag", "-d", "light", "v1")

    assert_equal "light", @repository.create_tag("light", "HEAD~1")
    assert_equal "v1", @repository.create_tag("v1", message: "Résumé", tagger: @tagger)
    assert_equal expected, git("show-ref", "--tags", "-d")
    assert_equal %w[light v1], @repository.tags
    git("fsck", "--strict")
  end

  def test_uses_the_configured_identity_and_tags_any_object
    @repository.create_tag("release/1.0", "HEAD^{tree}", message: "Tree")
    assert_equal "tree Fixture Author", git("for-each-ref", "--format=%(*objecttype) %(taggername)", "refs/tags").strip
    git("pack-refs", "--all")
    assert_equal ["release/1.0"], @repository.tags
    assert_equal "release/1.0", @repository.delete_tag("release/1.0")
    assert_empty git("tag")
  end

  def test_never_replaces_a_tag
    @repository.create_tag("v1", "HEAD~1")
    before = git("show-ref", "--tags")
    assert_raises(ArgumentError) { @repository.create_tag("v1") }
    assert_equal before, git("show-ref", "--tags")
  end

  def test_rejects_invalid_arguments
    ["-d", "a..b", "a b", "", "x.lock", "../heads/main"].each { |name| assert_raises(ArgumentError, name) { @repository.create_tag(name) } }
    assert_raises(ArgumentError) { @repository.create_tag("v1", "missing") }
    assert_raises(ArgumentError) { @repository.create_tag("v1", "0" * 40) }
    assert_raises(ArgumentError) { @repository.create_tag("v1", message: "a\0b") }
    assert_raises(ArgumentError) { @repository.create_tag("v1", tagger: @tagger) }
    assert_raises(Thuban::RefLockError) { @repository.delete_tag("missing") }
    assert_empty git("tag")
  end

  private

  def git(*arguments, environment: {})
    output, error, status = Open3.capture3(environment, "git", "-C", @directory, *arguments, binmode: true)
    assert status.success?, "git #{arguments.join(' ')}: #{error}"
    output
  end
end
