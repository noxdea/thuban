# frozen_string_literal: true

require "strscan"

module Thuban
  # An ordered snapshot of Git configuration. A variable written without "=" has the value true.
  class Config
    include Enumerable

    MAX_INCLUDE_DEPTH = 10
    MAX_FILE_SIZE = 16 * 1024 * 1024
    ESCAPES = {"n" => "\n", "t" => "\t", "b" => "\b"}.freeze
    SECTION = /\[[ \t]*([a-z0-9.-]+)(?:[ \t]+"((?:[^"\\\n]|\\.)*)")?[ \t]*\]/ni
    private_constant :ESCAPES, :SECTION

    class << self
      # Later sources override earlier ones: system, global, repository, worktree, then environment.
      def load(git_dir: nil, common_dir: git_dir)
        entries = []
        global_files.each { |path| read(path, entries, git_dir) }
        if common_dir
          read(File.join(common_dir, "config"), entries, git_dir)
          read(File.join(git_dir, "config.worktree"), entries, git_dir) if new(entries).bool("extensions.worktreeConfig")
        end
        new(entries.concat(environment_entries))
      end

      def parse(source)
        entries = []
        scan(source) { |key, value| entries << [key, value] }
        new(entries)
      end

      def normalize_key(key)
        section, name = key[/\A[^.]*/], key[/[^.]*\z/]
        "#{section.downcase}#{key[section.length...-name.length]}#{name.downcase}"
      end

      def config_home
        value = ENV["XDG_CONFIG_HOME"]
        !value || value.empty? ? File.join(Dir.home, ".config") : value
      end

      private

      def global_files
        files = []
        files << (ENV["GIT_CONFIG_SYSTEM"] || "/etc/gitconfig") unless ENV["GIT_CONFIG_NOSYSTEM"]
        return files << ENV["GIT_CONFIG_GLOBAL"] if ENV["GIT_CONFIG_GLOBAL"]

        files << File.join(config_home, "git", "config") << File.join(Dir.home, ".gitconfig")
      end

      def environment_entries
        ENV["GIT_CONFIG_COUNT"].to_i.clamp(0, 10_000).times.filter_map do |index|
          key = ENV["GIT_CONFIG_KEY_#{index}"]
          [normalize_key(key), ENV["GIT_CONFIG_VALUE_#{index}"].to_s] if key
        end
      end

      def read(path, entries, git_dir, depth = 0)
        return unless File.file?(path)
        raise CorruptObject, "Git config includes are nested too deeply" if depth > MAX_INCLUDE_DEPTH
        raise CorruptObject, "Git config is too large" if File.size(path) > MAX_FILE_SIZE

        scan(File.binread(path)) do |key, value|
          entries << [key, value]
          next unless value.is_a?(String) && included?(key, path, git_dir)

          read(File.expand_path(value, File.dirname(path)), entries, git_dir, depth + 1)
        end
      rescue Errno::ENOENT, Errno::EACCES
        nil
      end

      def included?(key, path, git_dir)
        return true if key == "include.path"
        return false unless git_dir && key.start_with?("includeif.") && key.end_with?(".path")

        kind, pattern = key.delete_prefix("includeif.").delete_suffix(".path").split(":", 2)
        case kind
        when "gitdir", "gitdir/i" then directory_matches?(pattern.to_s, path, git_dir, kind == "gitdir/i")
        when "onbranch"
          reference = File.binread(File.join(git_dir, "HEAD")).strip
          reference.start_with?("ref: refs/heads/") && matches?(pattern.to_s, reference.delete_prefix("ref: refs/heads/"))
        else false
        end
      end

      def directory_matches?(pattern, path, git_dir, ignore_case)
        if pattern.start_with?("~/")
          pattern = Dir.home + pattern[1..]
        elsif pattern.start_with?("./")
          pattern = File.dirname(File.realpath(path)) + pattern[1..]
        elsif !File.absolute_path?(pattern)
          pattern = "**/#{pattern}"
        end
        [git_dir, File.realpath(git_dir)].uniq.any? { |directory| matches?(pattern, directory, ignore_case) }
      end

      def matches?(pattern, text, ignore_case = false)
        pattern += "**" if pattern.end_with?("/")
        IgnoreMatcher.glob_expression(pattern, ignore_case: ignore_case)&.match?(text.b)
      end

      # Malformed lines are skipped so that one of them does not hide the rest of the file.
      def scan(source)
        scanner = StringScanner.new(source.b.delete_prefix("\xEF\xBB\xBF".b).gsub("\r\n", "\n"))
        section = nil
        until scanner.eos?
          next if scanner.skip(/\s+|[#;][^\n]*/n)

          if scanner.skip(SECTION)
            section = scanner[1].downcase
            section += ".#{scanner[2].gsub(/\\(.)/n, '\1')}" if scanner[2]
          elsif section && scanner.skip(/([a-z][a-z0-9-]*)[ \t]*(?:(=)|(?=[\n#;]|\z))/ni)
            key = "#{section}.#{scanner[1].downcase}".force_encoding(Encoding::UTF_8)
            yield key, scanner[2] ? scan_value(scanner) : true
          else
            scanner.skip(/[^\n]+/n)
          end
        end
      end

      def scan_value(scanner)
        value = "".b
        significant = 0
        quoted = false
        until scanner.eos?
          if scanner.skip(/\\\n/n)
            significant = value.length
          elsif scanner.skip(/"/n)
            quoted = !quoted
          elsif scanner.skip(/\\(.)/n)
            value << ESCAPES.fetch(scanner[1], scanner[1])
            significant = value.length
          elsif (text = scanner.scan(quoted ? /[^"\\\n]+/n : /[^"\\\s#;]+/n))
            value << text
            significant = value.length
          elsif (space = scanner.scan(/[^\S\n]+/n))
            value << space unless value.empty?
          else
            scanner.skip(/[^\n]*/n)
            break
          end
        end
        value.byteslice(0, significant).force_encoding(Encoding::UTF_8)
      end
    end

    def initialize(entries = [])
      @entries = entries.map { |key, value| [key, value.dup.freeze].freeze }.freeze
    end

    def each(&block)
      return enum_for(__method__) unless block

      @entries.each(&block)
      self
    end

    def [](key) = values(key).last

    def values(key)
      key = self.class.normalize_key(key)
      @entries.filter_map { |name, value| value if name == key }
    end

    def bool(key, default = false)
      value = self[key]
      case value.is_a?(String) ? value.downcase : value
      when true, "true", "yes", "on", /\A[+-]?0*[1-9]\d*[kmg]?\z/ then true
      when "false", "no", "off", "", /\A[+-]?0+[kmg]?\z/ then false
      else default
      end
    end
  end
end
