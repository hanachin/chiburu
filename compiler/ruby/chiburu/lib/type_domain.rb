# frozen_string_literal: true
module ChiburuPrototype
  # Finite alternatives, empty bottom, and absorbing unknown top. Saved
  # collection identities retain the established serialized union spelling.
  # Completion/pending, literals, points_to and effects belong to other domains.
  module TypeDomain
    def self.normalize(atoms)
      values=atoms.flat_map{|atom|atom.to_s.split('|')}.uniq
      return [:unknown].freeze if values.include?('unknown')
      %w[hash array].each do |family|
        pattern=/\Asaved_#{family}_(?:union_)?(\d+(?:_\d+)*)\z/
        members=values.select{|value|pattern.match?(value)}
        next if members.empty?
        ids=members.flat_map{|value|pattern.match(value)[1].split('_').map(&:to_i)}.uniq.sort
        values-=members
        values << "saved_#{family}_#{ids.one? ? ids.first : 'union_'+ids.join('_')}"
      end
      values.map(&:to_sym).uniq.sort.freeze
    end
    # A branch keeps every alternative that can satisfy its predicate.
    # bool covers both Ruby true and false, so truthiness cannot split it.
    def self.refine(atoms, predicate, truth)
      values = normalize(atoms)
      if predicate == :truthy
        return values if values == [:unknown]
        return normalize(values.select { |atom| truth ? atom != :nil : [:nil, :bool].include?(atom) })
      end
      kind = predicate.fetch(:kind).to_sym
      return truth ? normalize([kind]) : values if values == [:unknown]
      normalize(values.select { |atom| (atom == kind) == truth })
    end
  end
end
