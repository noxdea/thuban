# frozen_string_literal: true

module Thuban
  class IgnoreMatcher
    CHARACTER_CLASSES = %w[alnum alpha blank cntrl digit graph lower print punct space upper xdigit].freeze
    private_constant :CHARACTER_CLASSES
    Rule = Struct.new(:base, :expression, :negated, :directory, keyword_init: true)

    def self.load(root, extra_files: [], global: true)
      root = File.realpath(root)
      raise ArgumentError, "ignore root must be a directory" unless File.directory?(root)

      extra_files = Array(extra_files)
      matcher = base(root, global: global)
      matcher = discover(root, "", matcher, prune: extra_files.empty?)
      extra_files.each do |file|
        absolute = File.expand_path(file, root)
        relative = absolute.delete_prefix(root + File::SEPARATOR)
        base = absolute == relative ? "" : File.dirname(relative)
        matcher = add_file(matcher, absolute, base == "." ? "" : base)
      end
      matcher
    end

    # A pattern with a slash is matched like a path, byte by byte. Nil means it can never match.
    def self.glob_expression(pattern, prefix: "\\A", ignore_case: false)
      source = glob(pattern.b)
      source && Regexp.new("#{prefix}#{source}\\z".b,
        Regexp::NOENCODING | Regexp::MULTILINE | (ignore_case ? Regexp::IGNORECASE : 0))
    end

    def initialize(rules = [], ignore_case: false)
      @rules = rules.freeze
      @ignore_case = ignore_case
      @candidates = rules.reverse.map { |rule| [rule, rule.base.empty? ? "".b : "#{rule.base}/".b] }.freeze
    end

    def add(source, base: "")
      rules = source.b.delete_prefix("\xEF\xBB\xBF".b).lines.filter_map do |line|
        line = line.delete_suffix("\n").delete_suffix("\r")
        line = line.sub(/(?<!\\)(?:\\\\)*\K +\z/n, "")
        next if line.empty? || line.start_with?("#")

        negated = line.start_with?("!")
        line = line[1..] if negated
        directory = line.end_with?("/")
        line = line.delete_suffix("/") if directory
        anchored = line.include?("/")
        line = line.delete_prefix("/")
        next if line.empty?

        expression = self.class.glob_expression(line, prefix: anchored ? "\\A" : "(?:\\A|/)", ignore_case: @ignore_case)
        Rule.new(base: base.delete_suffix("/"), expression: expression, negated: negated, directory: directory) if expression
      end
      self.class.new(@rules + rules, ignore_case: @ignore_case)
    end

    def ignored?(path, directory: false)
      parts = path.to_s.b.sub(%r{\A\./}n, "").delete_suffix("/").split("/")
      parts.each_index.any? do |index|
        entry_ignored?(parts[0..index].join("/"), directory: index < parts.length - 1 || directory)
      end
    end

    # Judges one entry whose parent directories are known not to be ignored.
    def entry_ignored?(path, directory:)
      path = path.b
      rule, = @candidates.find do |rule, base|
        next if rule.directory && !directory

        path.start_with?(base) && rule.expression.match?(base.empty? ? path : path.byteslice(base.bytesize..))
      end
      rule ? !rule.negated : false
    end

    class << self
      # Rules that apply to the whole worktree, before any file inside it is read.
      def base(root, global: true)
        git_dir, common_dir = repository_git_dirs(root)
        config = Config.load(git_dir: git_dir, common_dir: common_dir)
        matcher = new(ignore_case: config.bool("core.ignoreCase"))
        matcher = add_file(matcher, global_ignore_file(root, config)) if global
        common_dir ? add_file(matcher, File.join(common_dir, "info", "exclude")) : matcher
      end

      def add_file(matcher, path, base = "")
        File.file?(path) ? matcher.add(File.binread(path), base: base) : matcher
      end

      private

      def discover(root, directory, matcher, prune:)
        %w[.gitignore .ignore].each do |name|
          path = File.join(root, directory, name)
          matcher = add_file(matcher, path, directory) unless File.symlink?(path)
        end
        Dir.children(File.join(root, directory)).sort.each do |name|
          next if name == ".git"

          relative = directory.empty? ? name : File.join(directory, name)
          absolute = File.join(root, relative)
          matcher = discover(root, relative, matcher, prune: prune) if File.directory?(absolute) && !File.symlink?(absolute) && (!prune || !matcher.ignored?(relative, directory: true))
        rescue Errno::ENOENT, Errno::EACCES, Errno::ELOOP
          next
        end
        matcher
      end

      def global_ignore_file(root, config)
        configured = config["core.excludesFile"]
        return File.expand_path(configured, root) if configured.is_a?(String)

        File.join(Config.config_home, "git", "ignore")
      end

      def repository_git_dirs(root)
        git_dir = File.join(root, ".git")
        if File.file?(git_dir)
          value = File.read(git_dir).strip
          return unless value.start_with?("gitdir: ")

          git_dir = File.expand_path(value.delete_prefix("gitdir: "), root)
        end
        return unless File.directory?(git_dir)

        common = File.join(git_dir, "commondir")
        common_dir = File.file?(common) ? File.expand_path(File.read(common).strip, git_dir) : git_dir
        [git_dir, common_dir]
      end

      def glob(pattern)
        result = "".b
        index = 0
        while index < pattern.length
          char = pattern[index]
          case char
          when "\\"
            index += 1
            return if index == pattern.length

            result << Regexp.escape(pattern[index])
          when "*"
            finish = index
            finish += 1 while pattern[finish + 1] == "*"
            if finish > index && (index.zero? || pattern[index - 1] == "/") && (finish == pattern.length - 1 || pattern[finish + 1] == "/")
              if pattern[finish + 1] == "/"
                result << "(?:[^/]+/)*"
                finish += 1
              else
                result << ".*"
              end
            else
              result << "[^/]*"
            end
            index = finish
          when "?"
            result << "[^/]"
          when "["
            content, index = bracket(pattern, index + 1)
            return unless content

            result << content
          else
            result << Regexp.escape(char)
          end
          index += 1
        end
        result
      end

      # Returns the expression for a bracket and the index of its closing "]".
      def bracket(pattern, index)
        negated = ["!", "^"].include?(pattern[index])
        index += 1 if negated
        first = index
        members = []
        until pattern[index] == "]" && index > first
          return if index >= pattern.length

          if pattern[index, 2] == "[:" && (name = pattern[index..][/\A\[:([^\]]*):\]/n, 1])
            return unless CHARACTER_CLASSES.include?(name)

            members << "[:#{name}:]"
            index += name.length + 4
            next
          end
          low, index = bracket_member(pattern, index)
          high = low
          high, index = bracket_member(pattern, index + 1) if pattern[index] == "-" && index + 1 < pattern.length && pattern[index + 1] != "]"
          return unless low && high

          # A reversed range still matches its first byte.
          high = low if high.ord < low.ord
          members << "#{escape_byte(low)}-#{escape_byte(high)}"
        end
        ["(?!/)[#{'^' if negated}#{members.join}]".b, index]
      end

      def bracket_member(pattern, index)
        index += 1 if pattern[index] == "\\"
        [pattern[index], index + 1]
      end

      def escape_byte(char) = format("\\x%02x", char.ord)
    end
  end
end
