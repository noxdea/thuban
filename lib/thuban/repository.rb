# frozen_string_literal: true

module Thuban
  class Repository
    attr_reader :root, :git_dir, :common_dir, :odb

    def initialize(path)
      directory = File.expand_path(path)
      directory = File.dirname(directory) unless File.directory?(directory)
      loop do
        location = File.join(directory, ".git")
        if File.directory?(location)
          @root, @git_dir = directory, location
          break
        elsif File.file?(location)
          value = File.read(location).strip
          raise ArgumentError, "invalid gitdir file" unless value.start_with?("gitdir: ")
          @root, @git_dir = directory, File.expand_path(value.delete_prefix("gitdir: "), directory)
          break
        elsif File.file?(File.join(directory, "HEAD")) && File.directory?(File.join(directory, "objects"))
          @root, @git_dir = nil, directory
          break
        end
        parent = File.dirname(directory)
        raise ArgumentError, "not a Git repository: #{path}" if parent == directory
        directory = parent
      end
      common = File.join(git_dir, "commondir")
      @common_dir = File.file?(common) ? File.expand_path(File.read(common).strip, git_dir) : git_dir
      config = File.join(common_dir, "config")
      extensions = Config.parse(File.file?(config) ? File.binread(config) : "")
      raise ArgumentError, "SHA-256 repositories are not supported" if extensions["extensions.objectFormat"].to_s.casecmp?("sha256")
      raise ArgumentError, "reftable repositories are not supported" if extensions["extensions.refStorage"].to_s.casecmp?("reftable")
      @odb = ObjectDatabase.new(File.join(common_dir, "objects"))
    end

    def object(oid) = odb.read(resolve(oid) || oid)
    def index = Index.new(File.join(git_dir, "index"))
    def head = resolve("HEAD")

    def signature(role: :author)
      current_signature(role, fallback: false)
    end

    def config = Config.load(git_dir: git_dir, common_dir: common_dir)

    def filemode?
      config.bool("core.fileMode", true)
    end

    def branch
      text = File.read(File.join(git_dir, "HEAD")).strip
      text.start_with?("ref: refs/heads/") ? text.delete_prefix("ref: refs/heads/") : nil
    end

    def refs
      result = {}
      packed = File.join(common_dir, "packed-refs")
      if File.file?(packed)
        File.foreach(packed) do |line|
          next if line.start_with?("#", "^")
          oid, name = line.strip.split(" ", 2)
          result[name] = oid if name && /\A[0-9a-f]{40}\z/.match?(oid)
        end
      end
      Dir.glob("refs/**/*", base: common_dir).sort.each do |name|
        next if name.end_with?(".lock") || !File.file?(File.join(common_dir, name))
        result[name] = resolve(name)
      end
      result
    end

    def branches = refs.keys.grep(%r{\Arefs/heads/}).map { |ref| ref.delete_prefix("refs/heads/") }.sort

    def resolve(name, seen = [])
      return name if /\A[0-9a-f]{40}\z/.match?(name.to_s)
      raise ArgumentError, "invalid Git reference" unless name.is_a?(String) && !name.empty? && !name.start_with?("/") && !name.split("/").any? { |piece| piece == ".." || piece.empty? } && !name.match?(/[\x00-\x20\\]/)
      raise CorruptObject, "cyclic symbolic reference" if seen.include?(name) || seen.length > 32
      candidates = name == "HEAD" || name.start_with?("refs/") ? [name] : ["refs/heads/#{name}", "refs/tags/#{name}", "refs/remotes/#{name}"]
      candidates.each do |candidate|
        directory = candidate == "HEAD" ? git_dir : common_dir
        path = File.join(directory, candidate)
        if File.file?(path)
          value = File.read(path).strip
          return resolve(value.delete_prefix("ref: "), seen + [name]) if value.start_with?("ref: ")
          raise CorruptObject, "invalid reference #{candidate}" unless value.match?(/\A[0-9a-f]{40}\z/)
          return value
        end
        packed = File.join(common_dir, "packed-refs")
        next unless File.file?(packed)
        File.foreach(packed) do |line|
          oid, reference = line.strip.split(" ", 2)
          return oid if reference == candidate && oid.match?(/\A[0-9a-f]{40}\z/)
        end
      end
      nil
    end

    def commit(reference = "HEAD")
      oid = resolve(reference)
      return nil unless oid
      seen = []
      loop do
        type, data = odb.read(oid)
        if type == "tag"
          raise CorruptObject, "cyclic annotated tag" if seen.include?(oid)
          seen << oid
          oid = data.lines.find { |line| line.start_with?("object ") }&.split&.last
          next
        end
        raise ArgumentError, "reference is not a commit" unless type == "commit"
        headers, message = data.split("\n\n", 2)
        values = headers.lines.reject { |line| line.start_with?(" ") }.map { |line| line.chomp.split(" ", 2) }
        encoding = values.assoc("encoding")&.last
        return Commit.new(oid: oid, tree: values.assoc("tree")&.last,
          parents: shallow?(oid) ? [] : values.select { |key, _| key == "parent" }.map(&:last),
          author: decode_text(values.assoc("author")&.last, encoding),
          committer: decode_text(values.assoc("committer")&.last, encoding),
          message: decode_text(message.to_s, encoding))
      end
    end

    def tree(reference = "HEAD")
      revision = commit(reference)
      revision ? read_tree(revision.tree) : {}
    end

    def blob(path, reference: "HEAD")
      revision = commit(reference)
      entry = revision && tree_entry(revision.tree, path)
      entry && entry.mode != 0o160000 ? odb.read(entry.oid).last : nil
    end

    def staged_blob(path)
      entry = index[path]
      entry ? odb.read(entry.oid).last : nil
    end

    def status = Status.new(self).call
    def blame(path, reference: "HEAD", differ: Porrima) = Blame.new(self).call(path, reference: reference, differ: differ)

    def worktree_content(path)
      absolute = worktree_path(path)
      return File.readlink(absolute).b if File.symlink?(absolute)
      File.file?(absolute) ? File.binread(absolute) : nil
    end

    def write(path, content)
      absolute = worktree_path(path)
      raise ArgumentError, "cannot write through a symlink" if File.symlink?(absolute)
      atomic_write(absolute, content, File.stat(absolute).mode & 0o777)
      content
    end

    def worktree_path(path, replacing: [])
      raise ArgumentError, "bare repository has no worktree" unless root
      raise ArgumentError, "unsafe worktree path" if path.empty? || path.start_with?("/") || path.b.split("/").any? { |part| ["..", ".git", ""].include?(part) }
      absolute = File.expand_path(path, root)
      raise ArgumentError, "path outside worktree" unless absolute.start_with?(root + "/")
      parent = File.dirname(absolute)
      while parent != root
        raise ArgumentError, "worktree parent is a symlink" if File.symlink?(parent) && !replacing.include?(parent.delete_prefix(root + "/"))
        parent = File.dirname(parent)
      end
      absolute
    end

    # Checkout is deliberately limited to a clean index and tracked worktree.
    # Untracked files are retained and any collision aborts before the first write.
    # Local edits survive in files that both branches share, as in Git.
    def checkout(name)
      raise ArgumentError, "unknown branch: #{name}" unless branches.include?(name)

      source = tree
      target = tree("refs/heads/#{name}")
      changed = (source.keys | target.keys).reject { |path| same_tree_entry?(source[path], target[path]) }.to_set
      current = index
      message = "checkout: moving from #{branch || head} to #{name}"
      RefStore.new(self).switch("refs/heads/#{name}", message: message) do
        ensure_checkout_keeps_edits!(current, changed)
        entries = current.entries.reject { |entry| changed.include?(entry.path) } + index_entries(target.slice(*changed))
        replace_repository_state(target.slice(*changed), entries, affected_paths: changed, current_index: current)
      end
      name
    end

    private

    # History ends at a shallow boundary: the parents it names were never fetched.
    def shallow?(oid)
      path = File.join(common_dir, "shallow")
      return false unless File.file?(path)

      stat = File.stat(path)
      key = [stat.mtime, stat.size, stat.ino]
      @shallow = [key, File.readlines(path, chomp: true).to_h { |line| [line, true] }] unless @shallow&.first == key
      @shallow.last.key?(oid)
    rescue Errno::ENOENT
      false
    end

    # Text whose declared encoding is unknown or wrong keeps its bytes.
    def decode_text(text, encoding)
      return unless text
      return text.dup.force_encoding(Encoding::UTF_8) if encoding.nil?

      text.dup.force_encoding(encoding).encode(Encoding::UTF_8)
    rescue ArgumentError, EncodingError
      text.dup.force_encoding(Encoding::UTF_8)
    end

    def current_signature(role, fallback:)
      prefix = case role
      when :author then "GIT_AUTHOR"
      when :committer then "GIT_COMMITTER"
      else raise ArgumentError, "role must be :author or :committer"
      end
      configured = config
      name = ENV["#{prefix}_NAME"] || configured["user.name"]
      email = ENV["#{prefix}_EMAIL"] || configured["user.email"]
      if fallback
        name ||= ENV["USER"] || "unknown"
        email ||= "unknown@localhost"
      end
      missing = {name: name, email: email}.filter_map { |key, value| key unless value.is_a?(String) && !value.empty? }
      raise ArgumentError, "Git #{role} identity is missing #{missing.join(' and ')}" unless missing.empty?

      now = Time.now
      value = Signature.new(name: name, email: email, time: now, offset: now.utc_offset)
      format_signature(value)
      value
    end

    def prune_empty_directories(paths)
      paths.sort_by { |path| -path.count("/") }.each do |path|
        parent = File.dirname(File.join(root, path))
        until parent == root
          begin
            Dir.rmdir(parent)
          rescue Errno::ENOTEMPTY, Errno::EEXIST, Errno::ENOENT, Errno::ENOTDIR
            break
          end
          parent = File.dirname(parent)
        end
      end
    end

    def atomic_write(path, data, mode, mtime = nil)
      Tempfile.create([".thuban-", ".tmp"], File.dirname(path)) do |file|
        file.binmode
        file.chmod(mode)
        file.write(data)
        file.flush
        file.fsync
        file.close
        File.utime(mtime, mtime, file.path) if mtime
        File.rename(file.path, path)
      end
    end

    def read_tree(oid, prefix = "", stack = [], result = {})
      raise CorruptObject, "tree nesting exceeds limit" if stack.length > 256 || stack.include?(oid)
      each_tree_entry(oid) do |mode, name, object|
        path = (prefix.b + name).force_encoding(Encoding::UTF_8)
        if mode == 0o40000
          read_tree(object, path + "/", stack + [oid], result)
        else
          result[path] = TreeEntry.new(path: path, oid: object, mode: mode)
        end
      end
      result
    end

    # Finds one file by reading only the trees on the way to it.
    def tree_entry(oid, path)
      *directories, file = path.b.split("/", -1)
      return unless file

      directories.each do |directory|
        oid = tree_child(oid, directory) { |mode| mode == 0o40000 }&.last
        return unless oid
      end
      mode, object = tree_child(oid, file) { |found| found != 0o40000 }
      mode && TreeEntry.new(path: path, oid: object, mode: mode)
    end

    def tree_child(oid, wanted)
      each_tree_entry(oid) { |mode, name, object| return [mode, object] if name == wanted && yield(mode) }
      nil
    end

    def each_tree_entry(oid)
      type, data = odb.read(oid)
      raise CorruptObject, "expected tree object" unless type == "tree"
      offset = 0
      while offset < data.bytesize
        ending = data.index("\0", offset)
        raise CorruptObject, "truncated tree entry" unless ending && ending + 21 <= data.bytesize
        mode, name = data.byteslice(offset, ending - offset).split(" ", 2)
        raise CorruptObject, "unsafe tree entry" unless mode&.match?(/\A[0-7]+\z/) && name && !["", ".", "..", ".git"].include?(name) && !name.include?("/")
        yield mode.to_i(8), name, data.byteslice(ending + 1, 20).unpack1("H*")
        offset = ending + 21
      end
    end
  end
end
