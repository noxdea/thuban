# frozen_string_literal: true

module Thuban
  # Yields the untracked paths Git would list: files, symlinks, and nested repositories ("path/").
  class WorktreeFiles
    include Enumerable

    def initialize(root, tracked_directory: ->(_path) { false })
      @root = File.realpath(root)
      @tracked_directory = tracked_directory
    end

    def each(&block)
      return enum_for(__method__) unless block

      walk("", IgnoreMatcher.base(@root), {}, &block)
      self
    end

    private

    def walk(directory, rules, visited, &block)
      absolute = directory.empty? ? @root : "#{@root}/#{directory}"
      stat = File.stat(absolute)
      return if visited[[stat.dev, stat.ino]]

      visited[[stat.dev, stat.ino]] = true
      names = Dir.children(absolute).sort
      ignore_file = "#{absolute}/.gitignore"
      rules = IgnoreMatcher.add_file(rules, ignore_file, directory) if names.include?(".gitignore") && !File.symlink?(ignore_file)
      names.each do |name|
        next if name == ".git"

        relative = directory.empty? ? name : "#{directory}/#{name}"
        entry = File.lstat("#{absolute}/#{name}")
        next if rules.entry_ignored?(relative, directory: entry.directory?)

        if entry.directory?
          nested = nested_repository?("#{absolute}/#{name}") && !@tracked_directory.call(relative)
          nested ? yield("#{relative}/") : walk(relative, rules, visited, &block)
        elsif entry.symlink? || entry.file?
          yield relative
        end
      rescue Errno::ENOENT, Errno::EACCES, Errno::ELOOP
        next
      end
    end

    def nested_repository?(path)
      location = "#{path}/.git"
      File.file?(location) || File.file?("#{location}/HEAD") && File.directory?("#{location}/objects")
    end
  end
end
