# frozen_string_literal: true

module Thuban
  class Repository
    # Yields commits in the order of git log. With a path, yields only those that changed that file or directory.
    def log(revision = "HEAD", limit:, path: nil)
      raise ArgumentError, "limit must be a positive integer" unless limit.is_a?(Integer) && limit.positive?
      return enum_for(__method__, revision, limit: limit, path: path) unless block_given?

      oid = rev_parse(revision)
      return if oid.nil? && revision == "HEAD"
      start = oid && peel(oid, "commit") or raise ArgumentError, "unknown commit: #{revision}"

      walk_log(start, path && log_path_parts(path)) do |commit|
        yield commit
        return if (limit -= 1).zero?
      end
      nil
    end

    private

    def log_path_parts(path)
      parts = path.b.delete_suffix("/").split("/", -1)
      raise ArgumentError, "path must be relative to the repository root" if parts.empty? || parts.any? { |part| ["", ".", ".."].include?(part) }

      parts
    end

    def walk_log(start, parts)
      queue = []
      seen = {}
      add = lambda do |oid|
        next if seen[oid]

        seen[oid] = true
        revision = require_commit(oid)
        date = commit_time(revision)
        # Of two commits with the same date, Git shows the one it met first.
        queue.insert(queue.bsearch_index { |queued, _| queued >= date } || queue.length, [date, revision])
      end
      add.call(start)
      while (revision = queue.pop&.last)
        parents = revision.parents
        if parts
          entry = path_entry(revision.tree, parts)
          # Like Git, a merge that took the path from one parent leaves the other side out.
          unchanged = parents.find { |oid| path_entry(require_commit(oid).tree, parts) == entry }
          parents = [unchanged] if unchanged
          changed = parents.empty? ? !entry.nil? : unchanged.nil?
        end
        yield revision if parts.nil? || changed
        parents.each(&add)
      end
    end

    def path_entry(tree, parts)
      parts.each_with_index.reduce([0o40000, tree]) do |(_, oid), (name, index)|
        tree_child(oid, name) { |mode| mode == 0o40000 || index == parts.length - 1 } || return
      end
    end
  end
end
