# frozen_string_literal: true

module Thuban
  # One path that differs between two trees. status is "A", "D", "M", or "T"; old or new is nil when absent.
  Change = Struct.new(:path, :status, :old, :new, keyword_init: true)

  class Repository
    # Lists the files that differ between two revisions, in path order. A nil side is an empty tree.
    def changes(from, to)
      old_tree, new_tree = [from, to].map do |revision|
        next unless revision

        oid = rev_parse(revision)
        (oid && peel(oid, "tree")) || raise(ArgumentError, "unknown revision: #{revision}")
      end
      changes = []
      compare_trees(old_tree, new_tree, "", 0, changes)
      changes.sort_by! { |change| change.path.b }
    end

    private

    # Subtrees with equal object IDs are skipped without being read.
    def compare_trees(old_tree, new_tree, prefix, depth, changes)
      raise CorruptObject, "tree nesting exceeds limit" if depth > 256

      old_entries, new_entries = [old_tree, new_tree].map { |oid| tree_children(oid) }
      (old_entries.keys | new_entries.keys).each do |name|
        old, new = old_entries[name], new_entries[name]
        next if old == new

        path = (prefix.b + name).force_encoding(Encoding::UTF_8)
        old_tree, new_tree = [old, new].map { |mode, oid| oid if mode == 0o40000 }
        compare_trees(old_tree, new_tree, "#{path}/", depth + 1, changes) if old_tree || new_tree
        old, new = [old, new].map { |mode, oid| TreeEntry.new(path: path, oid: oid, mode: mode) if mode && mode != 0o40000 }
        changes << Change.new(path: path, status: change_status(old, new), old: old, new: new) if old || new
      end
    end

    def tree_children(oid)
      entries = {}
      each_tree_entry(oid) { |mode, name, object| entries[name] = [mode, object] } if oid
      entries
    end

    def change_status(old, new)
      return old ? "D" : "A" unless old && new

      (old.mode & 0o170000) == (new.mode & 0o170000) ? "M" : "T"
    end
  end
end
