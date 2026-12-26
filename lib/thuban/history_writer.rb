# frozen_string_literal: true

module Thuban
  class Repository
    LEFT, RIGHT, BEHIND, SHARED = 1, 2, 4, 8
    private_constant :LEFT, :RIGHT, :BEHIND, :SHARED

    def each_commit(reference = "HEAD", limit:)
      raise ArgumentError, "limit must be a positive integer" unless limit.is_a?(Integer) && limit.positive?
      return enum_for(__method__, reference, limit: limit) unless block_given?

      start = commit(reference)
      return unless start

      walk_commits(start.oid, limit: limit) { |_, revision| yield revision }
      nil
    end

    def merge_base(a, b)
      left = require_commit(a).oid
      right = require_commit(b).oid
      marks = paint_history([left], [right]) { |mark| (mark & BEHIND).zero? }
      common = marks.keys.select { |oid| marks[oid] == LEFT | RIGHT | SHARED }
      common = common.reject { |oid| common.any? { |other| other != oid && ancestor?(oid, other) } }
      common.max_by { |oid| commit_time(commit(oid)) }
    end

    def reset(oid, mode: :mixed)
      raise ArgumentError, "invalid reset mode" unless %i[soft mixed hard].include?(mode)

      target = require_commit(oid)
      target_tree = tree(target.oid)
      previous = head
      RefStore.new(self).update("HEAD", target.oid, old_oid: previous, message: "reset: moving to #{oid}") do
        case mode
        when :mixed then replace_index(target_tree)
        when :hard then replace_repository_state(target_tree, target_tree)
        end
      end
    end

    def cherry_pick(oid)
      source = require_commit(oid)
      raise ArgumentError, "cannot cherry-pick a merge commit" if source.parents.length > 1

      base = source.parents.empty? ? {} : tree(source.parents.first)
      apply_commit_change(source, base, tree(source.oid), author: source.signature(role: :author), message: source.message,
        action: "cherry-pick")
    end

    def revert(oid)
      source = require_commit(oid)
      raise ArgumentError, "cannot revert a merge commit" if source.parents.length > 1

      base = source.parents.empty? ? {} : tree(source.parents.first)
      subject = source.message.lines.first.to_s.chomp
      message = "Revert \"#{subject}\"\n\nThis reverts commit #{source.oid}.\n"
      apply_commit_change(source, tree(source.oid), base, author: operation_signature, message: message, action: "revert")
    end

    private

    def require_commit(reference)
      commit(reference) || raise(ArgumentError, "unknown commit: #{reference}")
    end

    # The commits reachable from tips but not from known, and the known commits they build on.
    def commits_between(known, tips)
      marks = paint_history(tips, known) { |mark| mark == LEFT }
      added = marks.keys.select { |oid| marks[oid] == LEFT }.map { |oid| commit(oid) }
      boundary = added.flat_map(&:parents).uniq.reject { |oid| marks[oid] == LEFT }.map { |oid| commit(oid) }
      [added, boundary]
    end

    # Marks what each side reaches, newest first, for as long as the block accepts a waiting mark.
    # SHARED commits are reached from both sides. BEHIND ones are also behind another shared commit.
    def paint_history(left, right)
      marks = Hash.new(0)
      queue = []
      add = lambda do |oid, mark|
        next if marks[oid] & mark == mark

        marks[oid] |= mark
        revision = require_commit(oid)
        date = commit_time(revision)
        queue.insert(queue.bsearch_index { |queued, _| queued > date } || queue.length, [date, revision])
      end
      left.each { |oid| add.call(oid, LEFT) }
      right.each { |oid| add.call(oid, RIGHT) }
      while queue.any? { |_, revision| yield marks[revision.oid] }
        revision = queue.pop.last
        mark = marks[revision.oid] & ~SHARED
        if mark & (LEFT | RIGHT) == LEFT | RIGHT
          marks[revision.oid] |= SHARED
          mark |= BEHIND
        end
        revision.parents.each { |oid| add.call(oid, mark) }
      end
      marks
    end

    def commit_time(revision) = revision.committer.to_s.b[/> (-?\d+) [+-]\d+\z/n, 1].to_i

    def ancestor?(oid, descendant)
      walk_commits(descendant) { |visited, _| return true if visited == oid }
      false
    end

    def walk_commits(start, limit: nil)
      queue = [start]
      seen = {}
      cursor = 0
      while cursor < queue.length
        oid = queue[cursor]
        cursor += 1
        next if seen[oid]

        revision = require_commit(oid)
        seen[oid] = true
        queue.concat(revision.parents) unless limit && seen.length >= limit
        yield oid, revision
        break if limit && seen.length >= limit
      end
    end

    def apply_commit_change(source, base, incoming, author:, message:, action:)
      ensure_clean_tracked_state!
      current_oid = head
      raise ArgumentError, "cannot apply a commit on an unborn branch" unless current_oid

      current = tree(current_oid)
      result = apply_tree_change(base, incoming, current, action)
      raise ArgumentError, "#{action} is empty" if same_tree?(current, result)

      tree_oid = write_tree_from_entries(result.values)
      commit_oid = write_commit(tree: tree_oid, parents: [current_oid], author: author,
        committer: operation_signature, message: message)
      RefStore.new(self).update("HEAD", commit_oid, old_oid: current_oid,
        message: "#{action}: #{source.message.lines.first.to_s.strip}") do
        replace_repository_state(result, result)
      end
    end

    def apply_tree_change(base, incoming, current, action)
      result = current.dup
      conflicts = []
      (base.keys | incoming.keys).each do |path|
        original = base[path]
        ours = current[path]
        theirs = incoming[path]
        if same_tree_entry?(ours, original)
          theirs ? result[path] = theirs : result.delete(path)
        elsif !same_tree_entry?(ours, theirs) && !same_tree_entry?(original, theirs)
          merged = merge_tree_entry(original, ours, theirs)
          merged ? result[path] = merged : conflicts << path
        end
      end
      raise ArgumentError, "#{action} conflicts: #{conflicts.sort.join(', ')}" unless conflicts.empty?
      result
    end

    def same_tree?(left, right)
      left.keys.sort == right.keys.sort && left.all? { |path, entry| same_tree_entry?(entry, right[path]) }
    end

    def same_tree_entry?(left, right)
      return left.nil? && right.nil? unless left && right

      left.oid == right.oid && left.mode == right.mode
    end

    def merge_tree_entry(base, ours, theirs)
      entries = [base, ours, theirs]
      return unless entries.all? && entries.all? { |entry| [0o100644, 0o100755].include?(entry.mode) }

      mode = if ours.mode == base.mode then theirs.mode
      elsif theirs.mode == base.mode || ours.mode == theirs.mode then ours.mode end
      return unless mode

      contents = entries.map do |entry|
        type, content = odb.read(entry.oid)
        raise CorruptObject, "tree entry is not a blob" unless type == "blob"

        content
      end
      return if contents.any? { |content| content.include?("\0") }

      merged = Porrima::Merge.three_way(base: contents[0], ours: contents[1], theirs: contents[2])
      return unless merged.clean?

      TreeEntry.new(path: ours.path, oid: write_blob(merged.sections.join), mode: mode)
    end

    def ensure_clean_tracked_state!
      raise ArgumentError, "worktree/index must be clean" if status.any? { |entry| entry.index != "?" }
    end

    def replace_repository_state(worktree_tree, index_tree, remove_paths: [], affected_paths: nil, current_index: nil,
      validate: nil)
      raise ArgumentError, "bare repository has no worktree" unless root
      current_index ||= index
      current = current_index.entries.group_by(&:path).transform_values { |entries| entries.find { |entry| entry.stage.zero? } || entries.first }
      tracked = head ? tree(head).merge(current) : current
      index_path = File.join(git_dir, "index")
      lock_path = index_path + ".lock"
      begin
        lock = File.open(lock_path, File::WRONLY | File::CREAT | File::EXCL | File::BINARY, 0o644)
      rescue Errno::EEXIST
        raise IOError, "Git index is locked: #{lock_path}"
      end
      owns_lock = true
      changed = false
      begin
        raise RefLockError, "Git index changed since it was read" unless current_index.send(:source_unchanged?)
        kept = affected_paths ? {} : unchanged_index_entries(current, worktree_tree, index_tree)
        affected = affected_paths || (tracked.keys | worktree_tree.keys | remove_paths) - kept.keys
        backups = affected.to_h { |path| [path, worktree_backup(path)] }
        index_backup = File.file?(index_path) ? [File.binread(index_path), File.stat(index_path).mode & 0o777, File.mtime(index_path)] : nil
        validate&.call(current_index, backups)
        yield current_index if block_given?
        written = worktree_tree.except(*kept.keys)

        raise ArgumentError, "repository state update escaped its affected paths" unless
          (written.keys | remove_paths).all? { |path| affected.include?(path) }
        candidates = current_index.entries + worktree_tree.values + index_target_entries(index_tree)
        candidates.select! { |entry| affected.include?(entry.path) } if affected_paths
        raise ArgumentError, "submodule updates require separate worktree handling" if candidates.any? { |entry| entry.mode == 0o160000 }

        removed = affected_paths ? ((affected - worktree_tree.keys) | remove_paths) : ((tracked.keys - worktree_tree.keys) | remove_paths)
        check_worktree_collisions(worktree_tree, tracked, removed)
        contents = written.to_h { |path, entry| [path, odb.read(entry.oid).last] }
        validate&.call(current_index, backups)
        write_worktree_tree(written, contents, removed) do
          validate&.call(current_index, backups)
          changed = true
        end
        extensions = current_index.extensions.reject { |extension| Index::ENTRY_DEPENDENT_EXTENSIONS.include?(extension.byteslice(0, 4)) }
        entries = index_tree.is_a?(Array) ? refresh_index_entries(index_tree, worktree_tree, affected) : index_entries(index_tree, kept)
        lock.write(Index.encode(current_index.send(:settle, entries), extensions: extensions, version: current_index.version))
        lock.flush
        lock.fsync
        lock.close
        File.rename(lock_path, index_path)
        owns_lock = false
      rescue StandardError
        restore_worktree(backups, affected) if changed
        raise
      ensure
        lock&.close unless lock&.closed?
        File.unlink(lock_path) if owns_lock && File.exist?(lock_path)
      end
      -> { restore_repository_state(backups, affected, index_path, index_backup) }
    end

    # Files that already hold the target stay untouched, with their cached stat data and flags.
    # Status trusts assume-unchanged and skip-worktree entries, so edits that they hide are checked here.
    def unchanged_index_entries(current, worktree_tree, index_tree)
      dirty = status.to_h { |entry| [entry.path, true] }
      kept, replaced = current.partition do |path, entry|
        !dirty[path] && [worktree_tree, index_tree].all? { |target| same_tree_entry?(entry, target[path]) }
      end
      reject_overwritten!(replaced.map(&:last).select { |entry| hidden_edit?(entry) }.map(&:path))
      kept.to_h
    end

    def ensure_checkout_keeps_edits!(current, changed)
      raise ArgumentError, "resolve the index conflicts first" if current.entries.any? { |entry| entry.stage != 0 }

      edited = status.reject { |entry| entry.index == "?" }.map(&:path)
      hidden = current.entries.select { |entry| hidden_edit?(entry) }.map(&:path)
      reject_overwritten!((edited | hidden).select { |path| changed.include?(path) })
    end

    def hidden_edit?(entry)
      return false unless entry.assume_unchanged? || entry.skip_worktree?

      _, content = worktree_backup(entry.path)
      !content.nil? && ObjectDatabase.hash("blob", content) != entry.oid
    end

    def reject_overwritten!(paths)
      raise ArgumentError, "local changes would be overwritten: #{paths.sort.join(', ')}" unless paths.empty?
    end

    def index_target_entries(target)
      target.is_a?(Array) ? target : target.values
    end

    def refresh_index_entries(entries, worktree_tree, affected)
      entries.map do |entry|
        target = worktree_tree[entry.path]
        next entry unless entry.stage.zero? && target && affected.include?(entry.path)

        stat = matching_worktree_stat(entry.path, target)
        Index::Entry.new(path: entry.path, oid: entry.oid, mode: entry.mode, size: stat&.size.to_i,
          mtime: stat&.mtime.to_i, mtime_nsec: stat&.mtime&.nsec.to_i,
          ctime: stat&.ctime.to_i, ctime_nsec: stat&.ctime&.nsec.to_i,
          dev: stat&.dev.to_i, ino: stat&.ino.to_i, uid: stat&.uid.to_i, gid: stat&.gid.to_i,
          stage: 0, flags: 0, extended_flags: 0)
      end
    end

    def write_worktree_tree(target, contents, removed)
      removed.sort_by { |path| -path.count("/") }.each do |path|
        yield if block_given?
        absolute = worktree_path(path)
        File.unlink(absolute) if File.file?(absolute) || File.symlink?(absolute)
      end
      prune_empty_directories(removed)
      target.sort.each do |path, entry|
        yield if block_given?
        absolute = worktree_path(path)
        Dir.rmdir(absolute) if File.directory?(absolute) && !File.symlink?(absolute)
        FileUtils.mkdir_p(File.dirname(absolute))
        File.unlink(absolute) if File.file?(absolute) || File.symlink?(absolute)
        if entry.mode == 0o120000
          File.symlink(contents.fetch(path), absolute)
        else
          atomic_write(absolute, contents.fetch(path), entry.mode & 0o777)
        end
      end
    end

    def worktree_backup(path)
      absolute = worktree_path(path)
      return [:symlink, File.readlink(absolute).b] if File.symlink?(absolute)
      return [:file, File.binread(absolute), File.stat(absolute).mode & 0o777] if File.file?(absolute)

      nil
    end

    def restore_worktree(backups, affected)
      affected.sort_by { |path| -path.count("/") }.each do |path|
        absolute = worktree_path(path)
        File.unlink(absolute) if File.file?(absolute) || File.symlink?(absolute)
      end
      prune_empty_directories(affected)
      backups.each do |path, backup|
        next unless backup

        absolute = worktree_path(path)
        Dir.rmdir(absolute) if File.directory?(absolute) && !File.symlink?(absolute)
        FileUtils.mkdir_p(File.dirname(absolute))
        if backup[0] == :symlink
          File.symlink(backup[1], absolute)
        else
          atomic_write(absolute, backup[1], backup[2])
        end
      end
    end

    def restore_repository_state(backups, affected, index_path, index_backup)
      restore_worktree(backups, affected)
      if index_backup
        atomic_write(index_path, *index_backup)
      elsif File.file?(index_path) || File.symlink?(index_path)
        File.unlink(index_path)
      end
    end

    def check_worktree_collisions(target, current, removed)
      target.each_key do |path|
        absolute = worktree_path(path, replacing: removed)
        unless current.key?(path)
          if File.directory?(absolute) && !File.symlink?(absolute)
            Find.find(absolute) do |entry|
              next if File.directory?(entry) && !File.symlink?(entry)
              relative = entry.delete_prefix(root + File::SEPARATOR)
              raise ArgumentError, "untracked worktree collision: #{path}" unless removed.include?(relative)
            end
          elsif (File.exist?(absolute) || File.symlink?(absolute)) && !removed.include?(path)
            raise ArgumentError, "untracked worktree collision: #{path}"
          end
        end
        parent = File.dirname(absolute)
        until parent == root
          relative = parent.delete_prefix(root + File::SEPARATOR)
          if (File.file?(parent) || File.symlink?(parent)) && !removed.include?(relative)
            raise ArgumentError, "untracked worktree collision: #{relative}"
          end
          parent = File.dirname(parent)
        end
      end
    end

    def replace_index(target)
      current = index
      backup = File.file?(current.path) ? [File.binread(current.path), File.stat(current.path).mode & 0o777, File.mtime(current.path)] : nil
      current.entries.replace(index_entries(target))
      current.extensions.reject! { |extension| Index::ENTRY_DEPENDENT_EXTENSIONS.include?(extension.byteslice(0, 4)) }
      current.write
      -> do
        if backup
          atomic_write(current.path, *backup)
        elsif File.file?(current.path) || File.symlink?(current.path)
          File.unlink(current.path)
        end
      end
    end

    def index_entries(target, kept = {})
      target.sort.map do |path, entry|
        next kept[path] if kept[path]

        stat = matching_worktree_stat(path, entry)
        Index::Entry.new(path: path, oid: entry.oid, mode: entry.mode, size: stat&.size.to_i,
          mtime: stat&.mtime.to_i, mtime_nsec: stat&.mtime&.nsec.to_i,
          ctime: stat&.ctime.to_i, ctime_nsec: stat&.ctime&.nsec.to_i,
          dev: stat&.dev.to_i, ino: stat&.ino.to_i, uid: stat&.uid.to_i, gid: stat&.gid.to_i,
          stage: 0, flags: 0, extended_flags: 0)
      end
    end

    def matching_worktree_stat(path, entry)
      absolute = worktree_path(path)
      stat = File.lstat(absolute)
      mode = stat.symlink? ? 0o120000 : stat.file? ? 0o100000 | ((stat.mode & 0o100).positive? ? 0o755 : 0o644) : 0
      return unless mode == entry.mode

      content = stat.symlink? ? File.readlink(absolute).b : File.binread(absolute)
      stat if ObjectDatabase.hash("blob", content) == entry.oid
    rescue Errno::ENOENT, Errno::ENOTDIR
      nil
    end

    def operation_signature
      current_signature(:committer, fallback: true)
    end
  end
end
