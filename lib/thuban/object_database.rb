# frozen_string_literal: true

require_relative "pack"

module Thuban
  class ObjectDatabase
    MAX_ALTERNATES = 256
    MAX_OPEN_PACKS = 32
    private_constant :MAX_ALTERNATES, :MAX_OPEN_PACKS
    attr_reader :directory

    def initialize(directory)
      @directory = File.expand_path(directory)
      @packs = nil
    end

    def self.hash(type, data) = Digest::SHA1.hexdigest("#{type} #{data.bytesize}\0".b + data.b)

    def read(oid, seen = [])
      raise ArgumentError, "expected a full SHA-1 object id" unless /\A[0-9a-f]{40}\z/.match?(oid.to_s)
      raise CorruptObject, "cyclic object reference" if seen.include?(oid) || seen.length > 128
      loose = loose_path(oid)
      object = if loose
        inflated = Zlib::Inflate.inflate(File.binread(loose))
        header, data = inflated.split("\0", 2)
        type, size = header.split(" ", 2)
        raise CorruptObject, "invalid loose object header" unless %w[commit tree blob tag].include?(type) && size&.match?(/\A\d+\z/) && data && data.bytesize == size.to_i
        [type, data]
      else
        with_pack(oid) { |pack| pack.read(oid) { |base| read(base, seen + [oid]) } }
      end
      raise CorruptObject, "object SHA-1 mismatch: #{oid}" unless self.class.hash(*object) == oid
      object
    rescue Zlib::Error => error
      raise CorruptObject, error.message
    end

    # Reads only as much as the type needs, without checking the content.
    def type(oid, depth = 0)
      validate_oid(oid)
      raise CorruptObject, "cyclic object reference" if depth > 128
      loose = loose_path(oid)
      loose ? loose_type(loose) : with_pack(oid) { |pack| pack.type(oid) { |base| type(base, depth + 1) } }
    rescue Zlib::Error => error
      raise CorruptObject, error.message
    end

    # Object IDs that start with at least two hexadecimal digits.
    def with_prefix(prefix)
      loose = directories.flat_map do |directory|
        Dir.children(File.join(directory, prefix[0, 2])).map { |name| prefix[0, 2] + name }
      rescue Errno::ENOENT
        []
      end
      loose = loose.select { |oid| oid.start_with?(prefix) && oid.match?(/\A[0-9a-f]{40}\z/) }
      (loose + packs.flat_map { |pack| pack.with_prefix(prefix) }).uniq
    end

    def packs = @packs ||= load_packs

    private

    # This repository's object directory, then the ones it borrows from.
    def directories
      @directories ||= begin
        found = [directory]
        cursor = 0
        while cursor < found.length
          found |= alternates(found[cursor])
          raise CorruptObject, "too many alternate object directories" if found.length > MAX_ALTERNATES
          cursor += 1
        end
        found.freeze
      end
    end

    def alternates(directory)
      File.readlines(File.join(directory, "info", "alternates"), chomp: true, encoding: Encoding::UTF_8).filter_map do |line|
        File.expand_path(line, directory) unless line.empty? || line.start_with?("#")
      end
    rescue Errno::ENOENT, Errno::EACCES
      []
    end

    def loose_path(oid)
      directories.each do |directory|
        path = File.join(directory, oid[0, 2], oid[2..])
        return path if File.file?(path)
      end
      nil
    end

    def load_packs
      known = @packs.to_a.to_h { |pack| [pack.path, pack] }
      directories.flat_map { |directory| Dir.glob("pack/*.idx", base: directory).sort.map { |name| File.join(directory, name) } }
        .each_with_index.filter_map do |path, index|
          known[path.sub(/\.idx\z/, ".pack")] || Pack.new(path, keep_open: index < MAX_OPEN_PACKS)
        rescue Errno::ENOENT
          nil
        end
    end

    # Git may add or replace packs while this repository is open.
    def with_pack(oid)
      2.times do |attempt|
        @packs = load_packs if attempt.positive?
        pack = packs.find { |entry| entry.include?(oid) }
        return yield(pack) if pack
      rescue Errno::ENOENT
        next
      end
      raise KeyError, "Git object not found: #{oid}"
    end

    def loose_type(path)
      inflater = Zlib::Inflate.new
      header = "".b
      File.open(path, "rb") do |file|
        header << inflater.inflate(file.read(256) || break) until header.include?("\0")
      end
      type = header[/\A([a-z]+) \d+\0/n, 1]
      raise CorruptObject, "invalid loose object header" unless TYPES.include?(type)
      type
    ensure
      inflater&.close
    end
  end
end
