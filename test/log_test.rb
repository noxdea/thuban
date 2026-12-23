# frozen_string_literal: true

require_relative "test_helper"

class LogTest < Minitest::Test
  def setup
    @directory = Dir.mktmpdir("thuban-log-")
    @clock = 1_700_000_000
    git("init", "-q", "-b", "main")
  end

  def teardown = FileUtils.remove_entry(@directory)

  def test_matches_git_log_across_merges_and_paths
    write("lib/a.rb", "1\n")
    write("docs/guide.md", "guide\n")
    commit("First")
    write("lib/a.rb", "2\n")
    commit("Change a")
    git("switch", "-qc", "side", "HEAD~1")
    write("lib/b.rb", "b\n")
    commit("Add b on side")
    write("lib/a.rb", "2\n")
    commit("Same change to a on side")
    git("switch", "-q", "main")
    write("docs/guide.md", "more\n")
    commit("Change the guide")
    merge("side")
    git("rm", "-q", "docs/guide.md")
    commit("Remove the guide")
    write("docs", "now a file\n")
    commit("Replace the directory")

    assert_same_log(nil)
    ["lib", "lib/", "lib/a.rb", "lib/b.rb", "docs", "docs/guide.md", "missing", "lib/a.rb/x"].each { |path| assert_same_log(path) }
    assert_same_log("lib", "side")
    assert_equal git("log", "--format=%H", "-1", "HEAD~1", "--", "lib").split, repository.log("HEAD~1", path: "lib", limit: 1).map(&:oid)
  end

  def test_matches_git_log_on_a_random_history
    random = Random.new(20_261_224)
    write("a", "0\n")
    commit("0")
    branches = ["main"]
    40.times do |number|
      git("switch", "-q", branches.sample(random: random))
      case random.rand(6)
      when 0
        branches << "b#{number}"
        git("switch", "-qc", branches.last)
      when 1 then merge(branches.sample(random: random))
      else
        write(%w[a b/c b/d].sample(random: random), "#{random.rand(3)}\n")
        # Equal and backward dates occur after rebases and across machines.
        @clock += random.rand(-1..1)
        commit(number.to_s)
      end
    end

    branches.each { |branch| [nil, "a", "b", "b/c"].each { |path| assert_same_log(path, branch) } }
  end

  def test_stops_at_the_limit_and_validates_arguments
    assert_empty repository.log(limit: 1).to_a
    3.times { |number| write("a", number.to_s) && commit(number.to_s) }

    assert_equal git("log", "--format=%H", "-2").split, repository.log(limit: 2).map(&:oid)
    assert_equal ["2\n"], [].tap { |found| repository.log(limit: 1) { |commit| found << commit.message } }
    assert_raises(ArgumentError) { repository.log(limit: 0) }
    assert_raises(ArgumentError) { repository.log("missing", limit: 1).to_a }
    ["", "/a", "../a", "a//b"].each { |path| assert_raises(ArgumentError, path) { repository.log(path: path, limit: 1).to_a } }
  end

  private

  def repository = Thuban::Repository.new(@directory)

  def assert_same_log(path, revision = "HEAD")
    expected = git("log", "--format=%H", revision, "--", *path).split
    assert_equal expected, repository.log(revision, path: path, limit: 1_000).map(&:oid), [revision, path].inspect
  end

  def write(relative, contents)
    absolute = File.join(@directory, relative)
    FileUtils.mkdir_p(File.dirname(absolute))
    File.binwrite(absolute, contents)
  end

  def commit(message)
    git("add", "-A")
    git("commit", "-q", "--allow-empty", "-m", message)
  end

  def merge(branch)
    git("merge", "-q", "--no-ff", "-X", "ours", "-m", "Merge #{branch}", branch)
  end

  def git(*arguments)
    @clock += 1 if %w[merge commit].include?(arguments.first)
    identity = {"GIT_AUTHOR_NAME" => "A", "GIT_AUTHOR_EMAIL" => "a@example.invalid", "GIT_COMMITTER_NAME" => "C",
      "GIT_COMMITTER_EMAIL" => "c@example.invalid", "GIT_AUTHOR_DATE" => "@#{@clock} +0000", "GIT_COMMITTER_DATE" => "@#{@clock} +0000"}
    output, error, status = Open3.capture3(identity, "git", "-C", @directory, "-c", "core.autocrlf=false", *arguments, binmode: true)
    assert status.success?, "git #{arguments.join(' ')}: #{error}#{output}"
    output
  end
end
