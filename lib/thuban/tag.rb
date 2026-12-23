# frozen_string_literal: true

module Thuban
  class Repository
    def tags = refs.keys.grep(%r{\Arefs/tags/}).map { |ref| ref.delete_prefix("refs/tags/") }.sort

    # A message makes the tag annotated. An existing tag is never replaced.
    def create_tag(name, target = "HEAD", message: nil, tagger: nil)
      raise ArgumentError, "invalid tag name" if name.to_s.start_with?("-")
      raise ArgumentError, "a tagger needs a message" if tagger && message.nil?
      raise ArgumentError, "tag already exists: #{name}" if resolve("refs/tags/#{name}")

      oid = rev_parse(target)
      raise ArgumentError, "unknown revision: #{target}" unless oid && odb.exist?(oid)
      RefStore.new(self).send(:validate_ref, "refs/tags/#{name}")
      oid = write_tag(name, oid, message, tagger || signature(role: :committer)) if message
      update_ref("refs/tags/#{name}", oid, old_oid: nil, message: "tag: tagging #{oid}")
      name
    end

    def delete_tag(name)
      delete_ref("refs/tags/#{name}")
      name
    end

    private

    def write_tag(name, oid, message, tagger)
      raise TypeError, "message must be a String" unless message.is_a?(String)
      raise ArgumentError, "tag message contains NUL" if message.include?("\0")

      body = "object #{oid}\ntype #{odb.type(oid)}\ntag #{name}\ntagger #{format_signature(tagger)}\n\n".b << message.b
      body << "\n" unless body.end_with?("\n")
      odb.write("tag", body)
    end
  end
end
