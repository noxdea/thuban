# frozen_string_literal: true

module Thuban
  class Blame
    Line = Struct.new(:line, :text, :commit, :author, :original_line, :path, keyword_init: true)

    def initialize(repository)
      @repository = repository
    end

    def call(path, reference: "HEAD", differ: Porrima)
      revision = @repository.commit(reference)
      return [] unless revision
      current = @repository.blob(path, reference: revision.oid)
      return [] unless current
      result = Array.new(current.lines.length)
      oid = entry_oid(revision, path)
      pending = [[revision, path, oid, current, result.each_index.to_h { |index| [index, index] }]]
      until pending.empty?
        commit, current_path, current_oid, contents, unresolved = pending.pop
        parents = commit.parents.map { |parent_oid| @repository.commit(parent_oid) }
        # Like Git, a parent holding the same file takes every line.
        unchanged = parents.find { |parent| entry_oid(parent, current_path) == current_oid }
        if unchanged
          pending << [unchanged, current_path, current_oid, contents, unresolved]
          next
        end
        parents.each do |parent|
          break if unresolved.empty?
          parent_path = current_path
          parent_blob = entry_oid(parent, current_path)
          unless parent_blob
            parent_path = @repository.tree(parent.oid).values.find { |entry| entry.oid == current_oid }&.path
            parent_blob = current_oid
          end
          next unless parent_path
          previous = @repository.odb.read(parent_blob).last
          inherited = {}
          differ.edits(previous, contents).each do |edit|
            next unless edit.kind == :equal && unresolved.key?(edit.new_line - 1)
            inherited[edit.old_line - 1] = unresolved.delete(edit.new_line - 1)
          end
          pending << [parent, parent_path, parent_blob, previous, inherited] unless inherited.empty?
        end
        lines = contents.lines
        unresolved.each do |original, target|
          result[target] = Line.new(line: target + 1, text: lines[original].force_encoding(Encoding::UTF_8),
            commit: commit.oid, author: commit.author, original_line: original + 1, path: current_path)
        end
      end
      result
    end

    private

    def entry_oid(commit, path)
      entry = @repository.send(:tree_entry, commit.tree, path)
      entry.oid if entry && entry.mode != 0o160000
    end
  end
end
