# frozen_string_literal: true

ENV["MT_NO_PLUGINS"] = "1"
ENV["GIT_CONFIG_COUNT"] = "1"
ENV["GIT_CONFIG_KEY_0"] = "maintenance.auto"
ENV["GIT_CONFIG_VALUE_0"] = "false"
gem "minitest", "~> 5.0"
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
require "zlib"
require "thuban"

# Starting Git is slow, above all on Windows. The first test of a class builds its files with Git,
# and the other tests start with a copy of them.
module Fixture
  COPIES = {}

  def fixture(directory)
    copy, result = COPIES[self.class]
    if copy
      FileUtils.cp_r("#{copy}/.", directory, preserve: true)
      return result
    end

    yield.tap do |value|
      copy = Dir.mktmpdir("thuban-fixture-")
      FileUtils.cp_r("#{directory}/.", copy, preserve: true)
      COPIES[self.class] = [copy, value]
    end
  end
end
Minitest::Test.include(Fixture)
Minitest.after_run { Fixture::COPIES.each_value { |copy, _result| FileUtils.remove_entry(copy) } }
