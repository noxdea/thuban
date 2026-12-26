# frozen_string_literal: true

module Thuban
  class Index
    WRITABLE_MODES = [0o100644, 0o100755, 0o120000, 0o160000].freeze
    ENTRY_DEPENDENT_EXTENSIONS = %w[TREE EOIE IEOT FSMN UNTR].freeze

    def write
      lock_path = path + ".lock"
      FileUtils.mkdir_p(File.dirname(path))
      file = File.open(lock_path, File::WRONLY | File::CREAT | File::EXCL | File::BINARY, 0o644)
      owns_lock = true
      raise RefLockError, "Git index changed since it was read" unless source_unchanged?

      entries.replace(settle(entries))
      contents = self.class.encode(entries, extensions: extensions, version: version)
      file.write(contents)
      file.flush
      file.fsync
      file.close
      File.rename(lock_path, path)
      owns_lock = false
      @source_checksum = Digest::SHA1.digest(contents)
      find_racy(File.mtime(path))
      self
    rescue Errno::EEXIST
      raise IOError, "Git index is locked: #{lock_path}"
    ensure
      file&.close unless file&.closed?
      File.unlink(lock_path) if owns_lock && File.exist?(lock_path)
    end

    def stage(path, oid, mode, stat: nil)
      validate_entry(path, oid, mode)
      entry = Entry.new(path: path, oid: oid, mode: mode, stage: 0, flags: 0, extended_flags: 0,
        **stat_fields(stat))
      # As in Git, a file replaces a directory of the same name and the reverse.
      ancestors = path.enum_for(:scan, "/").map { path[0, Regexp.last_match.begin(0)] }
      children = "#{path}/"
      known = others = false
      entries.reject! do |current|
        if current.path == path then known = true
        elsif current.path.start_with?(children) || ancestors.include?(current.path) then others = true
        end
      end
      position = entries.bsearch_index { |current| (current.path.b <=> path.b).positive? }
      entries.insert(position || entries.length, entry)
      invalidate_entry_extensions(paths_changed: others || !known)
      entry
    end

    def unstage(path)
      validate_path(path)
      removed = entries.select { |entry| entry.path == path && entry.stage.zero? }
      entries.reject! { |entry| entry.path == path && entry.stage.zero? }
      invalidate_entry_extensions unless removed.empty?
      removed
    end

    def remove(path)
      validate_path(path)
      removed = entries.select { |entry| entry.path == path }
      entries.reject! { |entry| entry.path == path }
      invalidate_entry_extensions unless removed.empty?
      removed
    end

    def conflicts = entries.select { |entry| !entry.stage.zero? }

    def resolve(path, oid, mode)
      validate_path(path)
      raise ArgumentError, "path has no index conflict: #{path}" unless entries.any? { |entry| entry.path == path && !entry.stage.zero? }

      stage(path, oid, mode)
    end

    private

    # Git compares whole seconds, so it only trusts an entry that is older than the index file.
    def find_racy(time)
      @racy.clear
      entries.each { |entry| @racy[entry] = true if entry.mtime.to_i >= time.to_i && entry.size.to_i.positive? }
    end

    # A new index file is newer than these entries, which would hide an edit of the same size.
    # Without a size, Git compares the content.
    def settle(entries)
      return entries if @racy.empty?

      entries.map { |entry| @racy[entry] ? entry.dup.tap { |copy| copy.size = 0 } : entry }
    end

    def source_unchanged?
      @source_checksum == Digest::SHA1.digest(File.binread(path))
    rescue Errno::ENOENT
      @source_checksum.nil? && !File.symlink?(path)
    rescue SystemCallError
      false
    end

    def validate_entry(path, oid, mode)
      validate_path(path)
      raise ArgumentError, "expected a full SHA-1 object id" unless /\A[0-9a-f]{40}\z/.match?(oid.to_s)
      raise ArgumentError, "invalid index mode" unless WRITABLE_MODES.include?(mode)
    end

    def validate_path(path)
      safe = path.is_a?(String) && !path.empty? && !path.include?("\0") && !path.include?("\\") && !path.start_with?("/") &&
        !path.split("/").any? { |part| ["", ".", ".."].include?(part) || part.casecmp?(".git") }
      raise ArgumentError, "unsafe index path" unless safe
    end

    def stat_fields(stat)
      return {size: 0, mtime: 0, mtime_nsec: 0, ctime: 0, ctime_nsec: 0, dev: 0, ino: 0, uid: 0, gid: 0} unless stat

      mtime = stat_value(stat, :mtime)
      ctime = stat_value(stat, :ctime)
      {size: stat_value(stat, :size).to_i, mtime: mtime.to_i, mtime_nsec: mtime.respond_to?(:nsec) ? mtime.nsec : 0,
       ctime: ctime.to_i, ctime_nsec: ctime.respond_to?(:nsec) ? ctime.nsec : 0, dev: stat_value(stat, :dev).to_i,
       ino: stat_value(stat, :ino).to_i, uid: stat_value(stat, :uid).to_i, gid: stat_value(stat, :gid).to_i}
    end

    def stat_value(stat, name)
      stat.respond_to?(name) ? stat.public_send(name) : stat.fetch(name, 0)
    end

    # The untracked cache depends only on which paths are tracked.
    def invalidate_entry_extensions(paths_changed: true)
      stale = paths_changed ? ENTRY_DEPENDENT_EXTENSIONS : ENTRY_DEPENDENT_EXTENSIONS - ["UNTR"]
      extensions.reject! { |extension| stale.include?(extension.byteslice(0, 4)) }
    end
  end
end
