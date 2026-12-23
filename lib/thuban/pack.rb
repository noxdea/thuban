# frozen_string_literal: true

require "zlib"
require "digest/sha1"
require_relative "corrupt_object"

module Thuban
  class Pack
    TYPES = {1 => "commit", 2 => "tree", 3 => "blob", 4 => "tag"}.freeze
    MAX_OBJECT_SIZE = 512 * 1024 * 1024
    MAX_DELTA_DEPTH = 129
    HEADER_SIZE = 32
    READ_SIZE = 4_096
    # Positioned reads share one open file safely between threads and forks. Windows has none,
    # and an open file there would stop Git from replacing the pack.
    POSITIONED_READS = !Gem.win_platform?
    private_constant :MAX_DELTA_DEPTH, :HEADER_SIZE, :READ_SIZE, :POSITIONED_READS
    attr_reader :path

    def initialize(index_path, keep_open: false)
      @keep_open = keep_open && POSITIONED_READS
      @path = index_path.sub(/\.idx\z/, ".pack")
      read_index(File.binread(index_path))
      File.open(path, "rb") do |file|
        header = file.read(12)
        raise CorruptObject, "invalid pack header" unless header&.bytesize == 12 && header[0, 4] == "PACK" && [2, 3].include?(header[4, 4].unpack1("N"))
        raise CorruptObject, "pack/index object count mismatch" unless header[8, 4].unpack1("N") == @count
        file.seek(-20, IO::SEEK_END)
        raise CorruptObject, "pack/index checksum mismatch" unless file.read(20) == @pack_checksum
        @size = file.size
      end
      @cache = {}
    end

    def include?(oid) = !position(oid).nil?

    def with_prefix(prefix)
      found = []
      index = first_position([prefix.ljust(40, "0")].pack("H*"))
      while index < @count && (oid = name_at(index).unpack1("H*")).start_with?(prefix)
        found << oid
        index += 1
      end
      found
    end

    def offsets
      @offsets ||= @count.times.to_h { |index| [name_at(index).unpack1("H*"), offset_at(index)] }
    end

    def read(oid, &resolve) = read_at(offset_of(oid), [], &resolve)

    # Follows delta bases by header only. The block gives the type of a base outside this pack.
    def type(oid)
      offset = offset_of(oid)
      MAX_DELTA_DEPTH.times do
        type, _, base_offset, base_oid = parse_object_header(read_bytes(offset, HEADER_SIZE), offset)
        return TYPES[type] if TYPES.key?(type)
        return yield(base_oid) unless base_offset || include?(base_oid)
        offset = base_offset || offset_of(base_oid)
      end
      raise CorruptObject, "cyclic or excessive pack delta chain"
    end

    def self.apply_delta(base, delta)
      cursor = 0
      read_size = lambda do
        size = shift = 0
        loop do
          byte = delta.getbyte(cursor)
          raise CorruptObject, "truncated delta header" unless byte && shift <= 63
          cursor += 1
          size |= (byte & 0x7f) << shift
          break if (byte & 0x80).zero?
          shift += 7
        end
        size
      end
      source_size = read_size.call
      target_size = read_size.call
      raise CorruptObject, "delta base size mismatch" unless base.bytesize == source_size
      raise CorruptObject, "delta too large" if target_size > MAX_OBJECT_SIZE
      output = +"".b
      while cursor < delta.bytesize
        opcode = delta.getbyte(cursor)
        cursor += 1
        if (opcode & 0x80).positive?
          offset = length = 0
          7.times do |bit|
            next if (opcode & (1 << bit)).zero?
            byte = delta.getbyte(cursor)
            raise CorruptObject, "truncated delta copy" unless byte
            cursor += 1
            bit < 4 ? offset |= byte << (bit * 8) : length |= byte << ((bit - 4) * 8)
          end
          length = 0x10000 if length.zero?
          raise CorruptObject, "delta copy outside base" if offset + length > base.bytesize
          output << base.byteslice(offset, length)
        elsif opcode.positive?
          raise CorruptObject, "truncated delta insert" if cursor + opcode > delta.bytesize
          output << delta.byteslice(cursor, opcode)
          cursor += opcode
        else
          raise CorruptObject, "invalid delta opcode"
        end
        raise CorruptObject, "delta exceeds target size" if output.bytesize > target_size
      end
      raise CorruptObject, "delta target size mismatch" unless output.bytesize == target_size
      output
    end

    private

    def read_index(bytes)
      raise CorruptObject, "truncated pack index" if bytes.bytesize < 1064
      raise CorruptObject, "pack index checksum mismatch" unless Digest::SHA1.digest(bytes[0...-20]) == bytes[-20, 20]
      @pack_checksum = bytes[-40, 20]
      version = bytes.start_with?("\xfftOc".b) ? bytes[4, 4].unpack1("N") : 1
      raise CorruptObject, "unsupported pack index version #{version}" unless [1, 2].include?(version)
      start = version == 1 ? 0 : 8
      fanout = bytes[start, 1024].unpack("N*")
      raise CorruptObject, "invalid pack index fanout" unless fanout.each_cons(2).all? { |a, b| a <= b }
      @count = fanout.last
      @fanout = fanout.freeze
      @names = start + 1024 + (version == 1 ? 4 : 0)
      @stride = version == 1 ? 24 : 20
      minimum = start + 1024 + @count * (version == 1 ? 24 : 28) + 40
      raise CorruptObject, "truncated pack index entries" if minimum > bytes.bytesize
      @version = version
      @index = bytes.freeze
    end

    def name_at(index) = @index.byteslice(@names + index * @stride, 20)

    def offset_at(index)
      return @index.byteslice(@names + index * @stride - 4, 4).unpack1("N") if @version == 1

      positions = @names + @count * 24
      offset = @index.byteslice(positions + index * 4, 4).unpack1("N")
      return offset if offset < 0x80000000

      location = positions + @count * 4 + (offset & 0x7fffffff) * 8
      raise CorruptObject, "truncated 64-bit pack offset" if location + 8 > @index.bytesize - 40
      @index.byteslice(location, 8).unpack1("Q>")
    end

    def position(oid)
      name = [oid].pack("H*")
      return unless name.bytesize == 20

      index = first_position(name)
      index if index < @count && name_at(index) == name
    end

    # The first index entry whose name is not below the given one.
    def first_position(name)
      first = name.getbyte(0)
      low = first.zero? ? 0 : @fanout[first - 1]
      high = @fanout[first]
      while low < high
        middle = (low + high) / 2
        name_at(middle) < name ? low = middle + 1 : high = middle
      end
      low
    end

    def offset_of(oid)
      index = position(oid)
      raise KeyError, "object not in pack: #{oid}" unless index
      offset_at(index)
    end

    def read_bytes(offset, length)
      raise CorruptObject, "object offset outside pack" unless offset >= 12 && offset < @size - 20
      return File.open(path, "rb") { |file| file.seek(offset) && file.read(length) } unless @keep_open

      (@file ||= File.open(path, "rb")).pread(length, offset)
    end

    # Returns the type, inflated size, delta base, and header length of the object at an offset.
    def parse_object_header(bytes, offset)
      byte = bytes.getbyte(0)
      cursor = 1
      type = (byte >> 4) & 7
      size = byte & 15
      shift = 4
      while (byte & 0x80).positive?
        byte = bytes.getbyte(cursor)
        cursor += 1
        raise CorruptObject, "truncated pack object size" unless byte && shift <= 63
        size |= (byte & 0x7f) << shift
        shift += 7
      end
      raise CorruptObject, "pack object too large" if size > MAX_OBJECT_SIZE
      if type == 6
        byte = bytes.getbyte(cursor)
        cursor += 1
        raise CorruptObject, "truncated delta offset" unless byte
        distance = byte & 0x7f
        count = 0
        while (byte & 0x80).positive?
          byte = bytes.getbyte(cursor)
          cursor += 1
          count += 1
          raise CorruptObject, "invalid delta offset" unless byte && count <= 9
          distance = ((distance + 1) << 7) | (byte & 0x7f)
        end
        base_offset = offset - distance
        raise CorruptObject, "invalid delta base offset" unless base_offset >= 12 && base_offset < offset
      elsif type == 7
        raw = bytes.byteslice(cursor, 20)
        cursor += 20
        raise CorruptObject, "truncated delta reference" unless raw&.bytesize == 20
        base_oid = raw.unpack1("H*")
      elsif !TYPES.key?(type)
        raise CorruptObject, "invalid packed object type #{type}"
      end
      [type, size, base_offset, base_oid, cursor]
    end

    def read_at(offset, stack, &resolve)
      return @cache[offset] if @cache.key?(offset)
      raise CorruptObject, "cyclic or excessive pack delta chain" if stack.include?(offset) || stack.length >= MAX_DELTA_DEPTH
      stack = stack + [offset]
      chunk = read_bytes(offset, READ_SIZE)
      type, size, base_offset, base_oid, header = parse_object_header(chunk, offset)
      data = inflate(chunk.byteslice(header..), offset + chunk.bytesize, size)
      object = if base_offset || base_oid
        base_type, base = base_offset ? read_at(base_offset, stack, &resolve) : resolve.call(base_oid)
        [base_type, self.class.apply_delta(base, data)]
      else
        [TYPES.fetch(type), data]
      end
      # ponytail: bound object cache by count; byte budgeting if large blobs dominate.
      @cache.shift if @cache.length >= 128
      @cache[offset] = object.map(&:freeze).freeze
    end

    def inflate(chunk, position, size)
      inflater = Zlib::Inflate.new
      data = "".b
      loop do
        inflater.inflate(chunk) do |part|
          data << part
          raise CorruptObject, "packed object exceeds declared size" if data.bytesize > size
        end
        break if inflater.finished?
        raise CorruptObject, "truncated compressed object" if position >= @size - 20
        chunk = read_bytes(position, READ_SIZE * 16)
        position += chunk.bytesize
      end
      raise CorruptObject, "packed object size mismatch" unless data.bytesize == size
      data
    rescue Zlib::Error => error
      raise CorruptObject, error.message
    ensure
      inflater&.close
    end
  end
end
