# frozen_string_literal: true

require_relative "test_helper"

class ConfigTest < Minitest::Test
  def setup
    @directory = File.realpath(Dir.mktmpdir("thuban-config-"))
    git("init", "-q", "-b", "main")
    @config_path = File.join(@directory, ".git", "config")
  end

  def teardown = FileUtils.remove_entry(@directory)

  def test_reads_values_as_git_does
    source = <<~'CONFIG'
      [one] key = inline ; comment
      [Two "Sub.Name"]
      	Path = "quoted ; # value"  # comment
      	Escapes = "tab\there\nnext" \"quoted\"
      	long = first \
      	  second
      	flag
      	empty =
      	Path = last
      [three.OLD]
      	key = value
    CONFIG
    append(source)

    config = Thuban::Repository.new(@directory).config
    %w[one.key two.Sub.Name.path two.Sub.Name.escapes two.Sub.Name.long two.Sub.Name.empty three.old.key].each do |key|
      assert_equal git("config", "--get", key).chomp, config[key], key
    end
    assert_equal ["quoted ; # value", "last"], config.values("TWO.Sub.Name.PATH")
    assert_nil config["two.sub.name.path"]
    assert_equal true, config["two.Sub.Name.flag"]
    assert config.bool("two.Sub.Name.flag")
    refute config.bool("two.Sub.Name.empty", true)
    assert config.bool("missing.key", true)
  end

  def test_follows_includes_and_their_conditions
    File.binwrite(File.join(@directory, ".git", "extra"), "[extra]\n\tplain = yes\n[include]\n\tpath = nested\n")
    File.binwrite(File.join(@directory, ".git", "nested"), "[extra]\n\tnested = yes\n")
    File.binwrite(File.join(@directory, ".git", "branch"), "[extra]\n\tbranch = yes\n")
    File.binwrite(File.join(@directory, ".git", "other"), "[extra]\n\tother = yes\n")
    append(%([include]\n\tpath = extra\n[includeIf "onbranch:ma*"]\n\tpath = branch\n[includeIf "onbranch:x"]\n\tpath = other\n))
    append(%([includeIf "gitdir:#{@directory}/"]\n\tpath = other\n)) unless Gem.win_platform?

    config = Thuban::Repository.new(@directory).config
    %w[plain nested branch].each { |key| assert_equal "yes", config["extra.#{key}"], key }
    assert_equal "yes", config["extra.other"] unless Gem.win_platform?
  end

  def test_bounds_recursive_includes
    append("[include]\n\tpath = config\n[after]\n\tkey = value\n")

    error = assert_raises(Thuban::CorruptObject) { Thuban::Repository.new(@directory).config }
    assert_match(/nested too deeply/, error.message)
  end

  def test_opens_a_repository_with_undecodable_configuration
    append("[user]\n\tname = Andr\xE9\n\temail = a@example.invalid\n".b)

    repository = Thuban::Repository.new(@directory)
    assert_equal "Andr\xE9".b, repository.config["user.name"].b
    assert_empty repository.refs
  end

  def test_rejects_repository_formats_it_cannot_read
    append("[extensions] refStorage = reftable\n")

    error = assert_raises(ArgumentError) { Thuban::Repository.new(@directory) }
    assert_equal "reftable repositories are not supported", error.message
  end

  private

  def append(source) = File.open(@config_path, "ab") { |file| file.write(source) }

  def git(*arguments)
    output, error, status = Open3.capture3("git", "-C", @directory, *arguments, binmode: true)
    assert status.success?, "git #{arguments.join(' ')}: #{error}"
    output
  end
end
