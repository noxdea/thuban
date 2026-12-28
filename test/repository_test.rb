# frozen_string_literal: true

require_relative "test_helper"

class RepositoryTest < Minitest::Test
  def setup
    @directory = Dir.mktmpdir("thuban-git-")
    @first = fixture(@directory) do
      git("init", "-q", "-b", "main")
      git("config", "user.name", "Fixture Author")
      git("config", "user.email", "fixture@example.invalid")
      git("config", "core.autocrlf", "false")
      git("config", "maintenance.auto", "false")
      write("text.txt", "first\nsecond\nthird\n")
      git("add", ".")
      git("commit", "-qm", "Initial text")
      git("rev-parse", "HEAD").strip
    end
    @repository = Thuban::Repository.new(@directory)
  end

  def teardown = FileUtils.remove_entry(@directory)

  def git(*arguments, input: "")
    output, error, status = Open3.capture3("git", "-C", @directory, *arguments, stdin_data: input, binmode: true)
    assert status.success?, "git #{arguments.join(' ')}: #{error}"
    output
  end

  def write(path, contents)
    absolute = File.join(@directory, path)
    FileUtils.mkdir_p(File.dirname(absolute))
    File.binwrite(absolute, contents)
  end

  def test_loose_objects_refs_index_and_status
    assert_equal @first, @repository.head
    assert_equal "main", @repository.branch
    assert_equal ["main"], @repository.branches
    assert_equal "first\nsecond\nthird\n", @repository.blob("text.txt")
    assert_empty @repository.status
    write("text.txt", "first\nchanged\nthird\n")
    write("new.txt", "new")
    assert_equal({"new.txt" => "??", "text.txt" => " M"}, @repository.status.to_h { |entry| [entry.path, entry.code] })
    write(".gitignore", "ignored.txt\n")
    write("ignored.txt", "ignored")
    refute @repository.status.any? { |entry| entry.path == "ignored.txt" }
    File.symlink("missing.txt", File.join(@directory, "dangling"))
    assert_equal "??", @repository.status.find { |entry| entry.path == "dangling" }.code
    git("add", "text.txt")
    File.unlink(File.join(@directory, "text.txt"))
    assert_equal "MD", @repository.status.find { |entry| entry.path == "text.txt" }.code
    git("tag", "-a", "v1", "-m", "Version one", @first)
    git("pack-refs", "--all")
    assert_equal @first, @repository.commit("v1").oid
    assert_equal @first, @repository.resolve("main")
    assert_raises(ArgumentError) { @repository.resolve("../../config") }
  end

  def test_current_author_and_committer_signatures
    author = @repository.signature
    assert_equal ["Fixture Author", "fixture@example.invalid"], [author.name, author.email]
    assert_instance_of Time, author.time
    assert_equal author.time.utc_offset, author.offset

    environment = {
      "GIT_AUTHOR_NAME" => "Environment Author",
      "GIT_AUTHOR_EMAIL" => "author@example.invalid",
      "GIT_COMMITTER_NAME" => "Environment Committer",
      "GIT_COMMITTER_EMAIL" => "committer@example.invalid"
    }
    with_environment(environment) do
      author = @repository.signature(role: :author)
      committer = @repository.signature(role: :committer)
      assert_equal ["Environment Author", "author@example.invalid"],
        [author.name, author.email]
      assert_equal ["Environment Committer", "committer@example.invalid"],
        [committer.name, committer.email]
    end
  end

  def test_signature_rejects_missing_identity_and_invalid_role
    git("config", "--unset-all", "user.name")
    git("config", "--unset-all", "user.email")
    environment = {
      "GIT_CONFIG_NOSYSTEM" => "1",
      "GIT_CONFIG_GLOBAL" => File.join(@directory, "missing-global-config"),
      "GIT_AUTHOR_NAME" => nil,
      "GIT_AUTHOR_EMAIL" => nil
    }
    with_environment(environment) do
      error = assert_raises(ArgumentError) { @repository.signature }
      assert_equal "Git author identity is missing name and email", error.message
    end
    error = assert_raises(ArgumentError) { @repository.signature(role: :reviewer) }
    assert_equal "role must be :author or :committer", error.message
  end

  def test_filemode_uses_git_boolean_values_and_worktree_configuration
    git("config", "--unset-all", "core.filemode")
    environment = {
      "GIT_CONFIG_NOSYSTEM" => "1",
      "GIT_CONFIG_GLOBAL" => File.join(@directory, "missing-global-config")
    }
    with_environment(environment) do
      assert @repository.filemode?
      %w[false no off 0].each do |value|
        git("config", "core.filemode", value)
        refute @repository.filemode?, value
      end

      git("config", "core.filemode", "true")
      git("config", "extensions.worktreeConfig", "true")
      linked = File.join(@directory, "linked")
      git("worktree", "add", "-q", "-b", "linked", linked)
      other = Thuban::Repository.new(linked)
      File.binwrite(File.join(other.git_dir, "config.worktree"), "[core]\n filemode = false\n")
      assert @repository.filemode?
      refute other.filemode?
    end
  end

  def test_status_honors_core_filemode
    path = File.join(@directory, "text.txt")
    git("config", "core.filemode", "true")
    File.chmod(0o755, path)
    skip "filesystem does not expose executable bits" unless (File.stat(path).mode & 0o100).positive?

    assert_equal " M", @repository.status.find { |entry| entry.path == "text.txt" }.code
    git("config", "core.filemode", "false")
    assert_empty @repository.status
  end

  def test_status_detects_content_changes_when_filemode_is_disabled
    path = File.join(@directory, "text.txt")
    git("config", "core.filemode", "false")
    File.binwrite(path, "content changed\n")
    assert_equal " M", @repository.status.find { |entry| entry.path == "text.txt" }.code
  end

  def test_status_does_not_hide_type_changes_when_filemode_is_disabled
    path = File.join(@directory, "text.txt")
    git("config", "core.filemode", "false")
    File.unlink(path)
    File.symlink("missing.txt", path)
    assert_equal " T", @repository.status.find { |entry| entry.path == "text.txt" }.code
  end

  def test_blame_tracks_changes_and_renames
    write("text.txt", "first\nchanged\nthird\n")
    git("add", ".")
    git("commit", "-qm", "Change middle line")
    second = @repository.head
    blame = @repository.blame("text.txt")
    assert_equal [@first, second, @first], blame.map(&:commit)
    assert_equal [1, 2, 3], blame.map(&:original_line)
    git("mv", "text.txt", "renamed.txt")
    git("commit", "-qm", "Rename text")
    assert_equal [@first, second, @first], @repository.blame("renamed.txt").map(&:commit)
  end

  def test_packed_objects_and_both_delta_encodings
    12.times do |number|
      write("large.txt", (1..400).map { |line| "#{line}: persistent text #{line == number + 1 ? number : 0}\n" }.join)
      git("add", ".")
      git("commit", "-qm", "Revise text #{number}")
    end
    all = git("rev-list", "--objects", "--all").lines.map { |line| line.split.first }
    expected = all.to_h { |oid| [oid, [git("cat-file", "-t", oid).strip, git("cat-file", "-p", oid)]] }
    # cat-file -p prints a tree; use the raw type request for the byte oracle.
    expected.each { |oid, object| object[1] = git("cat-file", object[0], oid) }
    %w[--delta-base-offset --no-delta-base-offset].each do |encoding|
      packed = git("pack-objects", "--stdout", "--revs", "--all", "--window=50", "--depth=50", encoding)
      pack_path = File.join(@directory, "fixture.pack")
      File.binwrite(pack_path, packed)
      git("index-pack", pack_path)
      pack = Thuban::Pack.new(pack_path.sub(/\.pack$/, ".idx"))
      expected.each do |oid, object|
        assert_equal object.map(&:b), pack.read(oid) { |base| @repository.odb.read(base) }.map(&:b), "#{encoding}: #{oid}"
      end
      File.unlink(pack_path.sub(/\.pack$/, ".idx"))
    end
    git("gc", "--aggressive", "--prune=now")
    expected.each { |oid, object| assert_equal object.map(&:b), @repository.odb.read(oid).map(&:b) }
  end

  def test_index_version_four_and_git_worktree
    %w[a/b/one.txt a/b/two.txt a/c/three.txt].each { |path| write(path, path) }
    git("add", ".")
    git("update-index", "--index-version=4")
    assert_equal 4, @repository.index.version
    assert_equal %w[a/b/one.txt a/b/two.txt a/c/three.txt text.txt], @repository.index.entries.map(&:path)
    git("commit", "-qm", "Add nested paths")
    linked = File.join(@directory, "linked")
    git("worktree", "add", "-q", "-b", "linked", linked)
    other = Thuban::Repository.new(linked)
    assert_equal @repository.head, other.head
    assert_equal "linked", other.branch
    assert_empty other.status
  end

  def test_checkout_preserves_untracked_and_rejects_dirty_or_colliding_files
    git("checkout", "-qb", "other")
    write("text.txt", "other content\n")
    write("added.txt", "added")
    git("add", ".")
    git("commit", "-qm", "Other branch text")
    git("checkout", "-q", "main")
    write("untracked.txt", "keep")
    assert_equal "other", @repository.checkout("other")
    assert_equal "other content\n", File.read(File.join(@directory, "text.txt"))
    assert_equal "keep", File.read(File.join(@directory, "untracked.txt"))
    assert_equal "other", git("branch", "--show-current").strip
    assert_equal "?? untracked.txt\n", git("status", "--porcelain")
    @repository.checkout("main")
    write("added.txt", "collision")
    assert_raises(ArgumentError) { @repository.checkout("other") }
    assert_equal "main", @repository.branch
    assert_equal "collision", File.read(File.join(@directory, "added.txt"))
    write("text.txt", "dirty")
    assert_raises(ArgumentError) { @repository.checkout("other") }
  end

  def test_checkout_writes_only_changed_files_and_keeps_edits_elsewhere
    write("shared.txt", "shared\n")
    write("staged.txt", "before\n")
    git("add", ".")
    git("commit", "-qm", "Shared files")
    git("checkout", "-qb", "other")
    write("text.txt", "other content\n")
    git("commit", "-qam", "Other text")
    git("checkout", "-q", "main")
    old_time = Time.at(1_000_000_000)
    File.utime(old_time, old_time, File.join(@directory, "shared.txt"))
    write("staged.txt", "staged\n")
    git("add", "staged.txt")
    write("staged.txt", "edited\n")

    @repository.checkout("other")
    assert_equal ["other content\n", "edited\n"], %w[text.txt staged.txt].map { |name| File.read(File.join(@directory, name)) }
    assert_equal old_time, File.mtime(File.join(@directory, "shared.txt"))
    assert_equal "MM staged.txt\n", git("status", "--porcelain")
    assert_equal "main", git("rev-parse", "--abbrev-ref", "@{-1}").strip
    git("fsck", "--strict")

    write("text.txt", "edited too\n")
    error = assert_raises(ArgumentError) { @repository.checkout("main") }
    assert_equal "local changes would be overwritten: text.txt", error.message
    git("checkout", "-q", "text.txt")
    git("update-index", "--assume-unchanged", "text.txt")
    write("text.txt", "hidden edit\n")
    assert_raises(ArgumentError) { @repository.checkout("main") }
    assert_equal ["other", "hidden edit\n"], [@repository.branch, File.read(File.join(@directory, "text.txt"))]
  end

  def test_checkout_leaves_unchanged_submodules_alone
    git("update-index", "--add", "--cacheinfo", "160000,#{@first},vendor/module")
    git("commit", "-qm", "Add a submodule")
    git("checkout", "-qb", "other")
    write("text.txt", "other content\n")
    git("add", "text.txt")
    git("commit", "-qm", "Other")
    git("update-index", "--cacheinfo", "160000,#{git("rev-parse", "HEAD").strip},vendor/module")
    git("commit", "-qm", "Move the submodule")
    git("branch", "moved")
    git("reset", "-q", "--soft", "HEAD~1")
    git("reset", "-q")
    git("checkout", "-q", "main")

    @repository.checkout("other")
    assert_equal "other content\n", File.read(File.join(@directory, "text.txt"))
    assert_raises(ArgumentError) { @repository.checkout("moved") }
    assert_equal "other", @repository.branch
  end

  def test_checkout_restores_the_worktree_when_head_cannot_be_written
    git("checkout", "-qb", "other")
    write("text.txt", "other content\n")
    write("added.txt", "added")
    git("add", ".")
    git("commit", "-qm", "Other")
    git("checkout", "-q", "main")
    log = File.binread(File.join(@directory, ".git", "logs", "HEAD"))
    rename = File.method(:rename)
    fail_for_head = ->(from, to) { to.end_with?("/HEAD") ? raise(Errno::EIO) : rename.call(from, to) }
    File.stub(:rename, fail_for_head) { assert_raises(Errno::EIO) { @repository.checkout("other") } }

    assert_equal "main", git("branch", "--show-current").strip
    assert_equal "", git("status", "--porcelain")
    assert_equal log, File.binread(File.join(@directory, ".git", "logs", "HEAD"))
    refute File.exist?(File.join(@directory, ".git", "HEAD.lock"))
  end

  def test_corruption_is_reported
    index_path = File.join(@directory, ".git", "index")
    bytes = File.binread(index_path)
    bytes.setbyte(20, bytes.getbyte(20) ^ 1)
    File.binwrite(index_path, bytes)
    assert_raises(Thuban::CorruptObject) { @repository.index }
    assert_raises(Thuban::CorruptObject) { Thuban::Pack.apply_delta("abc", "\x03\x04\x91\x01\x04".b) }
  end

  def test_checkout_handles_file_directory_transitions_and_ignored_collisions
    git("checkout", "-qb", "directory")
    File.unlink(File.join(@directory, "text.txt"))
    write("text.txt/nested.txt", "nested")
    git("add", ".")
    git("commit", "-qm", "Replace file with directory")
    git("checkout", "-q", "main")
    @repository.checkout("directory")
    assert_equal "nested", File.read(File.join(@directory, "text.txt", "nested.txt"))
    @repository.checkout("main")
    assert_equal "first\nsecond\nthird\n", File.read(File.join(@directory, "text.txt"))
    @repository.checkout("directory")
    write(".git/info/exclude", "*.secret\n")
    write("text.txt/keep.secret", "ignored but preserved")
    assert_raises(ArgumentError) { @repository.checkout("main") }
    assert_equal "ignored but preserved", File.read(File.join(@directory, "text.txt", "keep.secret"))
    assert_equal "directory", @repository.branch
  end

  def test_blame_handles_deep_histories_without_ruby_recursion
    tree = @repository.commit.tree
    parent = @first
    1500.times do |number|
      contents = "tree #{tree}\nparent #{parent}\nauthor Fixture Author <fixture@example.invalid> #{number} +0000\ncommitter Fixture Author <fixture@example.invalid> #{number} +0000\n\nUnchanged text #{number}\n"
      oid = Thuban::ObjectDatabase.hash("commit", contents)
      write(".git/objects/#{oid[0, 2]}/#{oid[2..]}", Zlib::Deflate.deflate("commit #{contents.bytesize}\0" + contents))
      parent = oid
    end
    write(".git/refs/heads/main", "#{parent}\n")
    assert_equal [@first, @first, @first], @repository.blame("text.txt").map(&:commit)
  end

  def with_environment(values)
    previous = values.to_h { |key, _| [key, ENV[key]] }
    values.each { |key, value| value ? ENV[key] = value : ENV.delete(key) }
    yield
  ensure
    previous.each { |key, value| value ? ENV[key] = value : ENV.delete(key) }
  end


  def test_reads_a_repository_whose_path_holds_glob_characters
    parent = Dir.mktmpdir("thuban-glob-")
    git("gc", "-q")
    git("branch", "loose")
    path = File.join(parent, "a[1]{b}")
    FileUtils.cp_r(@directory, path)

    repository = Thuban::Repository.new(path)
    assert_equal({"refs/heads/loose" => @first, "refs/heads/main" => @first}, repository.refs)
    assert_equal "first\nsecond\nthird\n", repository.blob("text.txt")
  ensure
    FileUtils.remove_entry(parent)
  end

  def test_ignores_reference_lock_files
    File.binwrite(File.join(@directory, ".git", "refs", "heads", "main.lock"), "")

    assert_equal({"refs/heads/main" => @first}, @repository.refs)
  end

  def test_reads_nested_paths_that_are_not_ascii
    write("日本/ファイル.txt", "text\n")
    git("add", ".")
    git("commit", "-qm", "Add")

    assert_includes @repository.tree.keys, "日本/ファイル.txt"
    assert_equal "text\n", @repository.blob("日本/ファイル.txt")
    assert_empty @repository.status
    assert_equal ["text\n"], @repository.blame("日本/ファイル.txt").map(&:text)
  end

  def test_status_survives_a_tracked_path_that_is_not_utf8
    blob = git("rev-parse", "HEAD:text.txt").strip
    git("update-index", "-z", "--index-info", input: "100644 #{blob}\tcaf\xE9/x\0".b)

    status = @repository.status
    assert_equal [["caf\xE9/x".b, "A"]], status.map { |entry| [entry.path.b, entry.index] }
  end

  def test_history_ends_at_a_shallow_boundary
    write("text.txt", "first\nchanged\nthird\n")
    git("commit", "-qam", "Change")
    head = git("rev-parse", "HEAD").strip
    clone = Dir.mktmpdir("thuban-shallow-")
    source = Gem.win_platform? ? "file:///#{@directory}" : "file://#{@directory}"
    git("clone", "-q", "--depth", "1", source, File.join(clone, "copy"))
    repository = Thuban::Repository.new(File.join(clone, "copy"))

    assert_empty repository.commit.parents
    assert_equal [head], repository.each_commit(limit: 10).map(&:oid)
    assert_equal [head], repository.blame("text.txt").map(&:commit).uniq
    assert_equal head, repository.merge_base("HEAD", "HEAD")
  ensure
    FileUtils.remove_entry(clone)
  end

  def test_decodes_commits_through_their_encoding_header
    write("text.txt", "changed\n")
    git("-c", "i18n.commitEncoding=ISO-8859-1", "commit", "-qaF", "-", input: "Caf\xE9\n".b)
    assert_equal "Café\n", @repository.commit.message

    git("-c", "user.name=山田", "commit", "-q", "--allow-empty", "-m", "日本語")
    commit = @repository.commit
    assert_equal ["山田", "日本語\n"], [commit.signature.name, commit.message]
    assert_equal Encoding::UTF_8, commit.author.encoding
  end

  def test_reads_a_signature_without_an_email
    tree = git("rev-parse", "HEAD^{tree}").strip
    oid = git("hash-object", "-t", "commit", "-w", "--stdin",
      input: "tree #{tree}\nauthor Name <> 1700000000 +0000\ncommitter Name <> 1700000000 +0000\n\nText\n").strip

    assert_equal ["Name", ""], [@repository.commit(oid).signature.name, @repository.commit(oid).signature.email]
  end

  def test_status_honors_index_entry_flags
    %w[assumed.txt skipped.txt].each { |path| write(path, "old\n") }
    git("add", ".")
    git("commit", "-qm", "Add")
    git("update-index", "--assume-unchanged", "assumed.txt")
    git("update-index", "--skip-worktree", "skipped.txt")
    %w[assumed.txt skipped.txt].each { |path| write(path, "new\n") }
    write("announced.txt", "later\n")
    git("add", "-N", "announced.txt")

    assert_git_status
    assert_equal [["announced.txt", " A"]], @repository.status.map { |entry| [entry.path, entry.code] }
    assert_equal git("rev-parse", "HEAD^{tree}").strip, @repository.write_tree_from_index
  end

  def test_status_lists_a_nested_repository_once
    nested = File.join(@directory, "nested")
    write("nested/inside.txt", "inside\n")
    assert_git_status
    git("init", "-q", nested)
    write("nested/deep/inside.txt", "inside\n")

    assert_git_status
    assert_equal ["nested/"], @repository.status.map(&:path)
  end

  def test_status_of_a_submodule_that_is_not_checked_out
    git("update-index", "--add", "--cacheinfo", "160000,#{@first},module")
    git("commit", "-qm", "Add module")
    FileUtils.mkdir_p(File.join(@directory, "module"))

    assert_git_status
    assert_empty @repository.status
  end

  def test_status_when_files_and_directories_trade_places
    write("a", "a\n")
    write("b/c", "c\n")
    git("add", ".")
    git("commit", "-qm", "Add")
    File.unlink(File.join(@directory, "a"))
    FileUtils.rm_r(File.join(@directory, "b"))
    write("a/x", "x\n")
    write("b", "b\n")

    assert_git_status
  end

  def test_status_follows_only_the_ignore_files_git_reads
    write(".ignore", "hidden.txt\n")
    write("hidden.txt", "text\n")
    write(".gitignore", "\xEF\xBB\xBFbom.txt\ncaf\xE9\n[[:digit:]]*.log\n".b)
    %w[bom.txt 1a.log a1.log].each { |path| write(path, "text\n") }
    assert_git_status

    git("config", "core.ignoreCase", "true")
    write("BOM.TXT", "text\n")
    assert_git_status
  end

  def test_reads_objects_borrowed_from_another_repository
    git("gc", "-q")
    parent = Dir.mktmpdir("thuban-alternates-")
    copy = File.join(parent, "copy")
    git("clone", "-q", "--shared", "-c", "core.autocrlf=false", @directory, copy)
    repository = Thuban::Repository.new(copy)

    expected = git("rev-list", "--all", "--objects").lines.map { |line| line[0, 40] }
    expected.each do |oid|
      assert_equal git("cat-file", "-t", oid).strip, repository.object(oid).first
      assert_equal git("cat-file", "-t", oid).strip, repository.odb.type(oid)
      assert repository.odb.exist?(oid)
    end
    assert_empty repository.status
  ensure
    FileUtils.remove_entry(parent)
  end

  def test_keeps_reading_after_git_replaces_the_packs
    git("gc", "-q")
    repository = Thuban::Repository.new(@directory)
    commit = repository.commit
    git("commit", "-q", "--allow-empty", "-m", "Another")
    git("repack", "-adq")

    assert_equal commit.tree, git("rev-parse", "HEAD^{tree}").strip
    refute_empty repository.tree(commit.oid)
    assert_equal git("rev-parse", "HEAD").strip, repository.commit.oid
  end

  def test_pack_offsets_match_git
    git("gc", "-q")
    index_path = Dir.glob("pack-*.idx", base: File.join(@directory, ".git", "objects", "pack")).first
    index_path = File.join(@directory, ".git", "objects", "pack", index_path)
    pack = Thuban::Pack.new(index_path)
    expected = git("show-index", input: File.binread(index_path)).lines.to_h { |line| [line.split[1], line.split[0].to_i] }

    assert_equal expected, pack.offsets
    expected.each_key { |oid| assert pack.include?(oid) }
    refute pack.include?("0" * 40)
    refute pack.include?("f" * 40)
  end

  def assert_git_status
    expected = git("status", "--porcelain=v1", "-z", "-uall", "--no-renames").force_encoding("UTF-8").split("\0")
    assert_equal expected.sort, @repository.status.map { |entry| "#{entry.code} #{entry.path}" }.sort
  end
end
