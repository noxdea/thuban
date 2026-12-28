# frozen_string_literal: true

require "bundler/gem_tasks"
require "etc"
require "rake/testtask"

# The tests mostly wait for Git, so every processor runs a share of the test files. TEST=path runs one file alone.
shares = ENV["TEST"] ? 1 : Etc.nprocessors
test_shares = Dir["test/**/*_test.rb"].sort.group_by.with_index { |_, index| index % shares }.map do |number, files|
  Rake::TestTask.new("test:#{number}") do |test|
    test.description = nil
    test.libs << "lib" << "test"
    test.test_files = files
  end.name
end

desc "Run tests"
multitask test: test_shares

task default: :test
