# frozen_string_literal: true

module Thuban
  class Repository
    def stash_push(message: nil, include_untracked: false)
      current_head = head
      raise ArgumentError, "cannot stash on an unborn branch" unless current_head
      current_index = index
      raise ArgumentError, "cannot stash unresolved conflicts" unless current_index.conflicts.empty?

      changes = status
      untracked = changes.select { |entry| entry.index == "?" }.map(&:path).reject { |path| path.end_with?("/") }
      return nil unless changes.any? { |entry| entry.index != "?" } || (include_untracked && !untracked.empty?)

      identity = operation_signature
      description = "#{current_head[0, 7]} #{require_commit(current_head).message.lines.first.to_s.strip}"
      location = branch || "(no branch)"
      stash_message = message ? "On #{location}: #{message}" : "WIP on #{location}: #{description}"
      index_tree = write_tree_from_entries(committable_entries(current_index))
      index_commit = write_commit(tree: index_tree, parents: [current_head], author: identity,
        message: "index on #{location}: #{description}")
      parents = [current_head, index_commit]
      if include_untracked && !untracked.empty?
        untracked_tree = write_tree_from_entries(worktree_entries(untracked))
        parents << write_commit(tree: untracked_tree, author: identity,
          message: "untracked files on #{location}: #{description}")
      end
      # Like Git, a stash leaves out edits that assume-unchanged and skip-worktree entries hide.
      hidden = current_index.entries.select { |entry| entry.assume_unchanged? || entry.skip_worktree? }
      visible = (tree(current_head).keys | current_index.entries.map(&:path)) - hidden.map(&:path)
      worktree_tree = write_tree_from_entries(worktree_entries(visible) + hidden)
      oid = write_commit(tree: worktree_tree, parents: parents, author: identity, message: stash_message)
      RefStore.new(self).update("refs/stash", oid, old_oid: resolve("refs/stash"), message: stash_message) do
        replace_repository_state(tree(current_head), tree(current_head), remove_paths: include_untracked ? untracked : [])
      end
      oid
    end

    def stash_list
      stash_records.reverse.map { |record| require_commit(record_oid(record)) }
    end

    def stash_pop(index = 0)
      records, position = stash_position(index)
      restore_stash(record_oid(records.fetch(position)), "stash pop") do |worktree_tree, index_tree|
        drop_stash(records, position) { replace_repository_state(worktree_tree, index_tree) }
      end
    end

    # Restores a stash like stash_pop and keeps it in the list.
    def stash_apply(index = 0)
      records, position = stash_position(index)
      restore_stash(record_oid(records.fetch(position)), "stash apply") do |worktree_tree, index_tree|
        replace_repository_state(worktree_tree, index_tree)
      end
    end

    # Returns the object ID, which stays readable until Git prunes it.
    def stash_drop(index = 0)
      records, position = stash_position(index)
      drop_stash(records, position)
      record_oid(records.fetch(position))
    end

    private

    def stash_position(index)
      raise ArgumentError, "stash index must be a non-negative Integer" unless index.is_a?(Integer) && index >= 0

      records = stash_records
      position = records.length - index - 1
      raise ArgumentError, "stash not found: #{index}" if position.negative?

      [records, position]
    end

    def restore_stash(oid, action)
      ensure_clean_tracked_state!
      stored = require_commit(oid)
      raise CorruptObject, "invalid stash commit" unless stored.parents.length >= 2
      current_head = head
      raise ArgumentError, "cannot restore a stash on an unborn branch" unless current_head

      base_tree = tree(stored.parents[0])
      stored_index = tree(stored.parents[1])
      index_tree = apply_tree_change(base_tree, stored_index, tree(current_head), action)
      worktree_tree = apply_tree_change(stored_index, tree(stored.oid), index_tree, action)
      if stored.parents[2]
        untracked_tree = tree(stored.parents[2])
        collisions = untracked_tree.keys & worktree_tree.keys
        raise ArgumentError, "#{action} conflicts: #{collisions.sort.join(', ')}" unless collisions.empty?

        worktree_tree = worktree_tree.merge(untracked_tree)
      end
      yield worktree_tree, index_tree
      oid
    end

    def worktree_entries(paths)
      paths.sort.filter_map do |path|
        absolute = worktree_path(path)
        stat = File.lstat(absolute)
        next unless stat.file? || stat.symlink?

        contents = stat.symlink? ? File.readlink(absolute).b : File.binread(absolute)
        mode = stat.symlink? ? 0o120000 : (stat.mode & 0o100).positive? ? 0o100755 : 0o100644
        Index::Entry.new(path: path, oid: write_blob(contents), mode: mode, size: stat.size,
          mtime: stat.mtime.to_i, mtime_nsec: stat.mtime.nsec, ctime: stat.ctime.to_i, ctime_nsec: stat.ctime.nsec,
          dev: stat.dev, ino: stat.ino, uid: stat.uid, gid: stat.gid, stage: 0, flags: 0, extended_flags: 0)
      rescue Errno::ENOENT, Errno::ENOTDIR
        nil
      end
    end

    def stash_records
      path = File.join(common_dir, "logs", "refs", "stash")
      return [] unless File.file?(path)

      RefStore.new(self).send(:validate_storage_path, path)
      File.readlines(path, chomp: true, encoding: Encoding::BINARY)
    end

    def record_oid(record)
      oid = record.split(" ", 3)[1]
      raise CorruptObject, "invalid stash reflog" unless oid&.match?(/\A[0-9a-f]{40}\z/)

      oid
    end

    def drop_stash(records, position)
      kept = records.dup
      kept.delete_at(position)
      ref_path = File.join(common_dir, "refs", "stash")
      log_path = File.join(common_dir, "logs", "refs", "stash")
      locks = {}
      [ref_path, log_path].sort.each do |path|
        RefStore.new(self).send(:prepare_storage_path, path)
        locks[path] = File.open(path + ".lock", File::WRONLY | File::CREAT | File::EXCL | File::BINARY, 0o644)
      end
      unchanged = resolve("refs/stash") == record_oid(records.last) && stash_records == records
      raise RefLockError, "stash changed" unless unchanged
      metadata = [ref_path, log_path].to_h do |path|
        [path, File.file?(path) ? [File.binread(path), File.stat(path).mode & 0o777] : nil]
      end
      unless kept.empty?
        locks.fetch(ref_path).write("#{record_oid(kept.last)}\n")
        locks.fetch(log_path).write(kept.join("\n") + "\n")
        locks.each_value { |file| file.flush; file.fsync; file.close }
      end
      rollback = yield if block_given?
      begin
        if kept.empty?
          File.unlink(ref_path) if File.file?(ref_path)
          File.unlink(log_path) if File.file?(log_path)
        else
          [log_path, ref_path].each do |path|
            File.rename(locks.fetch(path).path, path)
            locks.delete(path)
          end
        end
      rescue StandardError
        restore_stash_metadata(metadata)
        rollback.call if rollback.respond_to?(:call)
        raise
      end
    rescue Errno::EEXIST => error
      raise RefLockError, "stash is locked: #{error.message}"
    ensure
      locks&.each_value do |file|
        file.close unless file.closed?
        File.unlink(file.path) if File.exist?(file.path)
      end
    end

    def restore_stash_metadata(metadata)
      metadata.each do |path, backup|
        if backup
          atomic_write(path, *backup)
        elsif File.file?(path) || File.symlink?(path)
          File.unlink(path)
        end
      end
    end
  end
end
