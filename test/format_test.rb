# frozen_string_literal: true

require_relative "test_helper"
require "stringio"

# Object, pack, and index files that Git writes, and ones that are broken.
class FormatTest < Minitest::Test
  COMMIT, TREE, BLOB, OFFSET_DELTA, REFERENCE_DELTA = 1, 2, 3, 6, 7
  OID = "1" * 40

  def setup
    @directory = File.realpath(Dir.mktmpdir("thuban-format-"))
    FileUtils.mkdir_p([path("objects/pack"), path("source")])
    @odb = Thuban::ObjectDatabase.new(path("objects"))
  end

  def teardown = FileUtils.remove_entry(@directory)

  def test_reads_every_kind_of_pack_git_writes
    git("init", "-q", "source")
    random = Random.new(1)
    noise = random.bytes(200_000)
    contents = ["", "a", "x" * 15, "x" * 16, "x" * 2047, "x" * 2048, "small\n", noise, "#{noise}end", "#{noise[0, 90_000]}cut#{noise[90_000..]}",
      "#{noise[70_000..]}moved", *Array.new(40) { |number| "#{"line\n" * 60}#{number}\n#{"more\n" * 60}" }]
    contents.each_with_index { |content, number| File.binwrite(path("source/#{number}"), content) }
    oids = git("hash-object", "-w", "--stdin-paths", input: contents.each_index.map { |number| "#{path("source/#{number}")}\n" }.join,
      directory: "source").split
    assert_equal contents.map { |content| Thuban::ObjectDatabase.hash("blob", content) }, oids

    [["--delta-base-offset"], []].each_with_index do |options, number|
      name = git("pack-objects", "-q", "--window=60", *options, "out#{number}", input: oids.join("\n"), directory: "source").strip
      pack = path("source/out#{number}-#{name}.pack")
      verified = git("verify-pack", "-v", pack.sub(/pack\z/, "idx")).lines.map(&:split).select { |fields| fields[1] == "blob" }
      assert_operator verified.count { |fields| fields.length == 7 }, :>, 30
      %w[1 2 2,0].each do |version|
        index = path("objects/pack/pack-#{number}-#{version.tr(",", "-")}.idx")
        FileUtils.cp(pack, index.sub(/idx\z/, "pack"))
        git("index-pack", "--index-version=#{version}", "-o", index, index.sub(/idx\z/, "pack"))
        [true, false].each do |keep_open|
          read = Thuban::Pack.new(index, keep_open: keep_open)
          base = ->(oid) { read.read(oid, &base) }
          assert_equal verified.to_h { |fields| [fields[0], fields[4].to_i] }, read.offsets
          contents.zip(oids).each do |content, oid|
            assert_equal ["blob", content.b], read.read(oid, &base)
            assert_equal "blob", read.type(oid)
          end
          assert_equal oids.select { |oid| oid.start_with?("0", "1") }.sort, read.with_prefix("0") + read.with_prefix("1")
          assert_empty read.with_prefix(oids.first[0, 39].next) - oids
          refute read.include?(OID)
          assert_raises(KeyError) { read.read(OID) }
          assert_raises(KeyError) { read.type(OID) }
        end
      end
      target = Thuban::ObjectDatabase.new(path("received#{number}"))
      progress = []
      received = Thuban::Pack.read_stream(StringIO.new(File.binread(pack)), target) { |*step| progress << step }
      assert_equal oids.sort, received.sort
      assert_equal Array.new(oids.length) { |count| [count + 1, oids.length] }, progress
      contents.zip(oids).each { |content, oid| assert_equal ["blob", content.b], target.read(oid) }
    end
  end

  def test_rejects_a_received_pack_that_is_broken
    long = "\x80".b * 11 + "\0"
    {
      "truncated pack" => "PACK" + "\0" * 27,
      "pack checksum mismatch" => pack([record(BLOB, "one")]).chop + "\xff".b,
      "invalid pack header" => [seal("PACK" + [4, 0].pack("N2")), seal("JUNK" + [2, 0].pack("N2"))],
      "pack object count mismatch" => pack([record(BLOB, "one"), record(BLOB, "two")], count: 1),
      "invalid packed object type 5" => pack([record(5, "one")]),
      "invalid packed object type 0" => pack([record(0, "one")]),
      "packed object exceeds declared size" => pack([record(BLOB, "one", size: 2)]),
      "packed object size mismatch" => pack([record(BLOB, "one", size: 4)]),
      "truncated compressed object" => pack([record(BLOB, Random.new(1).bytes(300)).byteslice(0, 200)]),
      "pack object too large" => pack([header(BLOB, 512 * 1024 * 1024 + 1)]),
      "truncated pack object size" => pack(["\xb0".b + long]),
      "invalid delta offset" => pack([record(BLOB, "one"), "\x60".b + long]),
      "invalid delta base offset" => [pack([record(OFFSET_DELTA, "", offset: 1)]), pack([record(BLOB, "one"), record(OFFSET_DELTA, "", offset: 0)])],
      "unresolved delta base" => [pack([record(REFERENCE_DELTA, delta("base", "base"), base: OID)]),
        pack([record(BLOB, "one"), record(OFFSET_DELTA, delta("base", "base"), offset: 3)])],
      "delta base size mismatch" => pack([record(BLOB, "one"), record(OFFSET_DELTA, delta("base", "base"), offset: record(BLOB, "one").bytesize)])
    }.each do |message, packs|
      Array(packs).each do |bytes|
        error = assert_raises(Thuban::CorruptObject, message) { Thuban::Pack.read_stream(StringIO.new(bytes.b), @odb) }
        assert_equal message, error.message
      end
    end
    [[header(BLOB, 3) + "not zlib"], [record(OFFSET_DELTA, delta("base", "base"), offset: 200), record(BLOB, "base")], ["\x70".b]].each do |records|
      assert_raises(Thuban::CorruptObject) { Thuban::Pack.read_stream(StringIO.new(pack(records)), @odb) }
    end
    assert_raises(Thuban::CorruptObject) { Thuban::Pack.read_stream(StringIO.new(pack([], count: 1)), @odb) }
    assert_raises(TypeError) { Thuban::Pack.read_stream(nil, @odb) }
    assert_raises(TypeError) { Thuban::Pack.read_stream(StringIO.new, nil) }
  end

  def test_receives_a_delta_whose_base_comes_later_or_is_already_there
    known = @odb.write("blob", "already known\n")
    base = Thuban::ObjectDatabase.hash("blob", "base\n")
    middle = Thuban::ObjectDatabase.hash("blob", "middle\n")
    records = [
      record(REFERENCE_DELTA, delta("middle\n", "last\n"), base: middle),
      record(REFERENCE_DELTA, delta("base\n", "middle\n"), base: base),
      record(REFERENCE_DELTA, delta("already known\n", "next\n"), base: known),
      record(BLOB, "base\n")
    ]
    oids = Thuban::Pack.read_stream(StringIO.new(pack(records)), @odb)
    assert_equal ["base\n", "last\n", "middle\n", "next\n"], oids.map { |oid| @odb.read(oid).last }.sort
  end

  def test_rejects_a_stored_pack_that_is_broken
    self_reference = Thuban::ObjectDatabase.hash("blob", "self")
    size = record(BLOB, "one").bytesize
    {
      "object SHA-1 mismatch: #{OID}" => [record(BLOB, "other")],
      "invalid packed object type 5" => [record(5, "one")],
      "packed object exceeds declared size" => [record(BLOB, "one", size: 2)],
      "packed object size mismatch" => [record(BLOB, "one", size: 4)],
      "truncated compressed object" => [record(BLOB, Random.new(1).bytes(300)).byteslice(0, 200)],
      "pack object too large" => [header(BLOB, 512 * 1024 * 1024 + 1)],
      "truncated pack object size" => ["\xb0".b + "\x80".b * 11],
      "invalid delta offset" => ["\x60".b + "\x80".b * 11],
      "invalid delta base offset" => [record(OFFSET_DELTA, "", offset: 1)],
      "cyclic object reference" => [record(REFERENCE_DELTA, delta("self", "self"), base: self_reference)],
      "delta copy outside base" => [record(OFFSET_DELTA, delta("one", "\x91\x01\x03".b, size: 3, raw: true), offset: size), record(BLOB, "one")]
    }.each do |message, records|
      oid = message.start_with?("cyclic") ? self_reference : OID
      # The object under test is the last one, so that a delta can point back.
      store(records.reverse, oid)
      error = assert_raises(Thuban::CorruptObject, message) { Thuban::ObjectDatabase.new(path("objects")).read(oid) }
      assert_equal message, error.message
    end

    store([record(BLOB, "one")], OID)
    {
      "object offset outside pack" => ->(index) { index.sub!([12].pack("N"), [5].pack("N")) },
      "truncated 64-bit pack offset" => ->(index) { index.sub!([12].pack("N"), [0x80000000].pack("N")) },
      "unsupported pack index version 3" => ->(index) { index[4, 4] = [3].pack("N") },
      "invalid pack index fanout" => ->(index) { index[8, 4] = [2].pack("N") },
      "truncated pack index" => ->(index) { index.replace(index[0, 1000]) },
      "truncated pack index entries" => ->(index) { index[8, 1024] = [2].pack("N") * 256 },
      "pack/index object count mismatch" => ->(index) { index.replace(index_of([], index[-20, 20])[0...-20]) },
      "pack/index checksum mismatch" => ->(index) { index[-20, 20] = "\0" * 20 }
    }.each do |message, change|
      index = File.binread(path("objects/pack/pack-1.idx"))[0...-20]
      change.call(index)
      File.binwrite(path("objects/pack/pack-2.idx"), seal(index))
      FileUtils.cp(path("objects/pack/pack-1.pack"), path("objects/pack/pack-2.pack"))
      error = assert_raises(Thuban::CorruptObject, message) { Thuban::Pack.new(path("objects/pack/pack-2.idx")).read(OID) }
      assert_equal message, error.message
    end
    File.binwrite(path("objects/pack/pack-2.idx"), File.binread(path("objects/pack/pack-1.idx")).chop + "x")
    assert_match(/index checksum/, assert_raises(Thuban::CorruptObject) { Thuban::Pack.new(path("objects/pack/pack-2.idx")) }.message)
    FileUtils.cp(path("objects/pack/pack-1.idx"), path("objects/pack/pack-2.idx"))
    [seal("PACK" + [4, 1].pack("N2")), "PACK", "JUNK" + "\0" * 40].each do |bytes|
      File.binwrite(path("objects/pack/pack-2.pack"), bytes)
      assert_match(/pack header/, assert_raises(Thuban::CorruptObject) { Thuban::Pack.new(path("objects/pack/pack-2.idx")) }.message)
    end
  end

  def test_applies_a_delta
    base = ("0".."9").to_a.join * 8000
    copy = ->(offset, length) do
      bytes = [offset, offset >> 8, offset >> 16, offset >> 24, length, length >> 8, length >> 16].map { |byte| byte & 0xff }
      used = bytes.each_index.select { |bit| bytes[bit].positive? }
      [0x80 | used.sum { |bit| 1 << bit }, *bytes.values_at(*used)].pack("C*")
    end
    [[0, 1], [5, 10], [300, 255], [256, 256], [70_000, 5000], [1, 79_999]].each do |offset, length|
      source = sizes(base.bytesize, length + 3)
      assert_equal "#{base[offset, length]}new", Thuban::Pack.apply_delta(base, source + copy.call(offset, length) + "\x03new")
    end
    assert_equal base[7, 0x10000], Thuban::Pack.apply_delta(base, sizes(base.bytesize, 0x10000) + "\x81\x07".b)

    {
      "truncated delta header" => ["", "\x81", "\x01\x80", "\x80" * 12],
      "delta base size mismatch" => [sizes(4, 0)],
      "delta too large" => [sizes(3, 512 * 1024 * 1024 + 1)],
      "truncated delta copy" => [sizes(3, 3) + "\x91\x00".b, sizes(3, 3) + "\x81".b],
      "delta copy outside base" => [sizes(3, 9) + "\x91\x01\x03".b],
      "truncated delta insert" => [sizes(3, 3) + "\x03ab"],
      "invalid delta opcode" => [sizes(3, 3) + "\0"],
      "delta exceeds target size" => [sizes(3, 2) + "\x03abc"],
      "delta target size mismatch" => [sizes(3, 4) + "\x03abc", sizes(3, 1)]
    }.each do |message, deltas|
      deltas.each do |bytes|
        error = assert_raises(Thuban::CorruptObject, bytes.inspect) { Thuban::Pack.apply_delta("one", bytes.b) }
        assert_equal message, error.message
      end
    end
  end

  def test_rejects_a_broken_loose_object
    good = @odb.write("blob", "text\n")
    assert_equal "blob", @odb.type(good)
    file = path("objects/11/#{"1" * 38}")
    FileUtils.mkdir_p(File.dirname(file))
    ["blob 5\0four", "blob 3\0four", "blob x\0x", "note 1\0x", "blob 4", "blob\0"].each do |raw|
      File.binwrite(file, Zlib::Deflate.deflate(raw))
      assert_match(/invalid loose object header/, assert_raises(Thuban::CorruptObject, raw) { @odb.read(OID) }.message)
    end
    ["note 1\0x", "blob\0", "blob 4"].each do |raw|
      File.binwrite(file, Zlib::Deflate.deflate(raw))
      assert_match(/invalid loose object header/, assert_raises(Thuban::CorruptObject, raw) { @odb.type(OID) }.message)
    end
    File.binwrite(file, Zlib::Deflate.deflate("blob 1\0x"))
    assert_equal "object SHA-1 mismatch: #{OID}", assert_raises(Thuban::CorruptObject) { @odb.read(OID) }.message
    File.binwrite(file, "not compressed")
    assert_raises(Thuban::CorruptObject) { @odb.read(OID) }
    assert_raises(Thuban::CorruptObject) { @odb.type(OID) }
    ["", nil, "1" * 39, "1" * 41, "#{OID}\n", "A" * 40].each do |oid|
      assert_raises(ArgumentError) { @odb.read(oid) }
      assert_raises(ArgumentError) { @odb.type(oid) }
      assert_raises(ArgumentError) { @odb.exist?(oid) }
    end
    assert_raises(KeyError) { @odb.read("2" * 40) }
  end

  def test_rejects_a_broken_index
    file = path("index")
    entry = Thuban::Index::Entry.new(path: "dir/file", oid: OID, mode: 0o100644)
    good = Thuban::Index.encode([entry])[0...-20]
    four = Thuban::Index.encode([entry, entry.dup.tap { |copy| copy.path = "dir/other" }], version: 4)[0...-20]
    assert_equal ["dir/file"], load_index(file, good).map(&:path)
    assert_equal %w[dir/file dir/other], load_index(file, four).map(&:path)
    {
      "invalid Git index" => ["DIRC", "JUNK" + good[4..]],
      "unsupported Git index version 5" => [good.dup.tap { |bytes| bytes[4, 4] = [5].pack("N") }],
      "unsupported Git index version 1" => [good.dup.tap { |bytes| bytes[4, 4] = [1].pack("N") }],
      "truncated Git index entry" => [good.dup.tap { |bytes| bytes[8, 4] = [2].pack("N") }],
      "invalid index extended flags" => [good.dup.tap { |bytes| bytes[72, 2] = [0x4008].pack("n") }],
      "unterminated index path" => [good.sub(/dir\/file\0+\z/, "dir/filename")],
      "unsafe index path" => ["\0", "/ab", "../a", ".git/a", "a/../b", "a/.git"].map { |name| good.sub("dir/file", name.ljust(8, "\0")) },
      "truncated index extension" => ["#{good}TREE"],
      "truncated index extension payload" => ["#{good}TREE#{[9].pack("N")}12345678"],
      "unsupported mandatory index extension sdir" => ["#{good}sdir#{[0].pack("N")}"],
      "index path prefix outside previous path" => [four.sub("\x04other".b, "\x09other".b)],
      "invalid index path prefix" => [four.sub("\x04other".b, "\xff\xffother".b)]
    }.each do |message, sources|
      sources.each do |source|
        error = assert_raises(Thuban::CorruptObject, message) { load_index(file, source) }
        assert_equal message, error.message
      end
    end
    assert_equal ["ZZZZ\0\0\0\x03abc", "AAAA\0\0\0\0"], load_index(file, "#{good}ZZZZ#{[3].pack("N")}abcAAAA#{[0].pack("N")}").extensions
  end

  def test_refuses_to_write_an_index_git_would_reject
    encode = ->(version: 2, extensions: [], **changes) do
      Thuban::Index.encode([Thuban::Index::Entry.new(path: "file", oid: OID, mode: 0o100644, **changes)], version: version, extensions: extensions)
    end
    [2, 3, 4].each { |version| assert_kind_of String, encode.call(version: version) }
    [1, 5].each { |version| assert_match(/version #{version}/, assert_raises(ArgumentError) { encode.call(version: version) }.message) }
    ["", "/a", "a//b", "../a", "a/..", ".git/config", "a\0b"].each do |name|
      assert_equal "unsafe index path", assert_raises(ArgumentError, name) { encode.call(path: name) }.message
    end
    [-1, 4].each { |stage| assert_equal "invalid index stage", assert_raises(ArgumentError) { encode.call(stage: stage) }.message }
    assert_match(/SHA-1/, assert_raises(ArgumentError) { encode.call(oid: "1") }.message)
    [{flags: 0x4000}, {extended_flags: 0x4000}].each do |flags|
      assert_match(/version 3 or 4/, assert_raises(ArgumentError) { encode.call(**flags) }.message)
      assert_kind_of String, encode.call(version: 3, **flags)
    end
    [nil, "TREE", "TREE\0\0\0\x01", "TREE\0\0\0\0x", "tree\0\0\0\0"].each do |extension|
      assert_equal "invalid index extension", assert_raises(ArgumentError) { encode.call(extensions: [extension]) }.message
    end
  end

  private

  def path(name) = File.join(@directory, name)

  def git(*arguments, input: "", directory: ".")
    output, error, status = Open3.capture3("git", "-C", path(directory), *arguments, stdin_data: input, binmode: true)
    assert status.success?, "git #{arguments.join(' ')}: #{error}"
    output
  end

  def seal(bytes) = bytes.b + Digest::SHA1.digest(bytes.b)
  def pack(records, count: records.length) = seal("PACK".b + [2, count].pack("N2") + records.join)

  def number(value)
    bytes = []
    begin
      byte = value & 0x7f
      value >>= 7
      bytes << (value.positive? ? byte | 0x80 : byte)
    end while value.positive?
    bytes.pack("C*")
  end

  def sizes(source, target) = number(source) + number(target)

  def header(type, size)
    rest = size >> 4
    first = (type << 4) | (size & 15)
    rest.zero? ? [first].pack("C") : [first | 0x80].pack("C") + number(rest)
  end

  # A distance below 128 fits in one byte. A larger one takes two here.
  def record(type, data, size: data.bytesize, offset: nil, base: nil)
    distance = offset && (offset < 128 ? [offset] : [0x80 | ((offset >> 7) - 1), offset & 0x7f]).pack("C*")
    header(type, size) + distance.to_s.b + [base.to_s].pack("H*") + Zlib::Deflate.deflate(data)
  end

  def delta(source, target, size: target.bytesize, raw: false)
    sizes(source.bytesize, size) + (raw ? target : [target.bytesize].pack("C") + target.b)
  end

  def index_of(entries, checksum)
    counts = Array.new(256) { |first| entries.count { |oid, _| oid.to_i(16) >> 152 <= first } }
    names = entries.map { |oid, _| [oid].pack("H*") }.join
    seal("\xfftOc".b + [2, *counts].pack("N*") + names + "\0" * 4 * entries.length + entries.map(&:last).pack("N*") + checksum)
  end

  # Stores a pack whose last record has the given name.
  def store(records, oid)
    bytes = pack(records)
    offset = 12 + records[0...-1].sum(&:bytesize)
    File.binwrite(path("objects/pack/pack-1.pack"), bytes)
    names = Array.new(records.length - 1) { |number| [format("ff%038x", number), 12] }
    File.binwrite(path("objects/pack/pack-1.idx"), index_of([[oid, offset], *names], bytes[-20, 20]))
  end

  def load_index(file, bytes)
    File.binwrite(file, seal(bytes))
    Thuban::Index.new(file)
  end
end
