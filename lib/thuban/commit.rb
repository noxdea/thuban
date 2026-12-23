# frozen_string_literal: true

module Thuban
  Commit = Struct.new(:oid, :tree, :parents, :author, :committer, :message, keyword_init: true) do
    def signature(role: :author)
      raise ArgumentError, "role must be :author or :committer" unless %i[author committer].include?(role)

      match = public_send(role).to_s.b.match(/\A(.+) <([^<>]*)> (-?\d+) ([+-]\d{4})\z/n)
      raise CorruptObject, "invalid commit signature" unless match

      name, email = match.values_at(1, 2).map { |value| value.force_encoding(Encoding::UTF_8) }
      Signature.new(name: name, email: email, time: match[3].to_i, offset: match[4])
    end
  end
end
