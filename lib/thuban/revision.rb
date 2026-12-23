# frozen_string_literal: true

module Thuban
  class Repository
    REVISION = /\A(?<name>(?:[^~^:@]|@(?!\{))*)(?<selector>@\{[^}]*\})?(?<steps>(?:~\d*|\^\{[^}]*\}|\^\d*)*)(?::(?<path>.*))?\z/m
    REVISION_STEP = /~\d*|\^\{[^}]*\}|\^\d*/
    REFERENCE_PREFIXES = ["", "refs/", "refs/tags/", "refs/heads/", "refs/remotes/"].freeze
    private_constant :REVISION, :REVISION_STEP, :REFERENCE_PREFIXES

    # Resolves a revision expression to an object ID as git rev-parse does, or returns nil.
    def rev_parse(expression)
      match = REVISION.match(expression) if expression.is_a?(String)
      valid = match && (!match[:name].empty? || match[:selector])
      raise ArgumentError, "unsupported revision: #{expression.inspect}" unless valid

      oid = match[:selector] ? select_revision(match[:name], match[:selector][2...-1]) : named_revision(match[:name])
      match[:steps].scan(REVISION_STEP) { |step| oid &&= follow_revision(oid, step) }
      return oid unless match[:path] && oid

      tree = peel(oid, "tree")
      # As in Git, "directory/" names the directory but "file/" names nothing.
      *directories, last = match[:path].b.split("/", -1)
      directories.each { |name| tree &&= tree_child(tree, name) { |mode| mode == 0o40000 }&.last }
      last.nil? || last.empty? ? tree : tree && tree_child(tree, last) { true }&.last
    end

    private

    def named_revision(name)
      return head if name == "@"
      return name if name.match?(/\A[0-9a-f]{40}\z/)

      reference = full_reference(name)
      return resolve_reference(reference) if reference
      return unless name.match?(/\A[0-9a-fA-F]{4,39}\z/)

      found = odb.with_prefix(name.downcase)
      raise ArgumentError, "ambiguous object id: #{name}" if found.length > 1
      found.first
    end

    # Unlike resolve, this follows Git's order, where a tag hides a branch of the same name.
    def full_reference(name)
      return if name.start_with?("/", "-") || name.split("/", -1).any? { |part| part.empty? || part.start_with?(".") } || name.match?(/[\x00-\x20\\]/)

      candidates = REFERENCE_PREFIXES.map { |prefix| prefix + name } << "refs/remotes/#{name}/HEAD"
      candidates.find { |candidate| candidate.match?(/\A(?:refs\/.+|[A-Z][A-Z_]*)\z/m) && resolve_reference(candidate) }
    end

    def resolve_reference(name)
      return resolve(name) if name == "HEAD" || name.start_with?("refs/")

      path = File.join(git_dir, name)
      File.file?(path) ? File.binread(path)[/\A(?:ref: )?(\S+)/, 1]&.then { |value| resolve(value) } : nil
    end

    def select_revision(name, selector)
      name = branch || "HEAD" if name.empty?
      name = "HEAD" if name == "@"
      case selector
      when "upstream", "u" then upstream_reference(name)&.then { |reference| resolve(reference) }
      when /\A\d+\z/
        reference = full_reference(name)
        records = reference ? reflog(reference) : []
        position = selector.to_i
        return resolve_reference(reference) if position.zero? && reference
        records[-1 - position]&.split(" ", 3)&.at(1)
      else raise ArgumentError, "unsupported revision selector: @{#{selector}}"
      end
    end

    def upstream_reference(name)
      name = branch if name == "HEAD"
      settings = config
      remote, merge = settings["branch.#{name}.remote"], settings["branch.#{name}.merge"]
      return unless name && remote.is_a?(String) && merge.is_a?(String)
      return merge if remote == "."

      normalize_fetch_refspecs(settings.values("remote.#{remote}.fetch")).each do |pattern, destination|
        match = pattern.match(merge)
        return destination.sub("*", match[1].to_s) if match && destination
      end
      nil
    end

    def follow_revision(oid, step)
      return peel(oid, step[2...-1]) if step.start_with?("^{")

      count = step.length == 1 ? 1 : step[1..].to_i
      oid = peel(oid, "commit")
      return oid && (count.zero? ? oid : commit(oid).parents[count - 1]) if step.start_with?("^")

      count.times { oid &&= commit(oid).parents.first or break }
      oid
    end

    # Follows tags, and a commit to its tree, until the wanted type is found. "" means any but a tag.
    def peel(oid, wanted)
      raise ArgumentError, "unsupported revision type: #{wanted}" unless ["", "object", "commit", "tree", "blob", "tag"].include?(wanted)

      129.times do
        type = odb.type(oid)
        return oid if wanted == "object" || type == wanted || (wanted.empty? && type != "tag")

        case type
        when "tag" then oid = odb.read(oid).last[/\Aobject ([0-9a-f]{40})\n/, 1] || raise(CorruptObject, "invalid tag object")
        when "commit" then return wanted == "tree" ? commit(oid).tree : nil
        else return
        end
      end
      raise CorruptObject, "tag nesting exceeds limit"
    end
  end
end
