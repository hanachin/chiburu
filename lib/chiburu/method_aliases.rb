# frozen_string_literal: true

module Chiburu
  # Canonical built-in method names for mruby 4.0.0.
  #
  # Keep this owner-scoped: names such as include? mean different things on
  # Array, Hash and String.  Only documented aliases or methods backed by the
  # same mruby implementation are listed here.
  module MethodAliases
    ALIASES = {
      array: {
        'slice' => '[]',
        'size' => 'length',
        'append' => 'push',
        'prepend' => 'unshift',
        'filter!' => 'select!'
      },
      hash: {
        'has_key?' => 'key?',
        'include?' => 'key?',
        'member?' => 'key?',
        'has_value?' => 'value?',
        'size' => 'length',
        'store' => '[]=',
        'update' => 'merge!',
        'each_pair' => 'each',
        'filter' => 'select',
        'filter!' => 'select!'
      },
      string: {
        'slice' => '[]',
        'size' => 'length',
        'to_sym' => 'intern',
        'to_str' => 'to_s',
        'next' => 'succ',
        'next!' => 'succ!',
        'each_codepoint' => 'codepoints',
        'concat' => '<<'
      }
    }.transform_values(&:freeze).freeze

    module_function

    def canonical(owner, name)
      table = ALIASES.fetch(owner)
      value = name.to_s
      seen = {}
      while (next_name = table[value])
        raise ArgumentError, "method alias cycle: #{owner}##{value}" if seen[value]
        seen[value] = true
        value = next_name
      end
      value
    end

    def aliases_for(owner, canonical_name)
      canonical_name = canonical(owner, canonical_name)
      ALIASES.fetch(owner).filter_map do |alias_name, _|
        alias_name if canonical(owner, alias_name) == canonical_name
      end.freeze
    end

    def equivalent_names(owner, name)
      canonical_name = canonical(owner, name)
      ([canonical_name] + aliases_for(owner, canonical_name)).freeze
    end

    def canonicalize(owner, names)
      names.map { |name| canonical(owner, name) }.uniq
    end

    def fnv1a(name)
      name.bytes.reduce(2_166_136_261) { |hash, byte| ((hash ^ byte) * 16_777_619) & 0xffff_ffff }
    end

    def render_rust
      body = ["// Generated from lib/chiburu/method_aliases.rb. Do not edit by hand."]
      ALIASES.each do |owner, aliases|
        body << "#[inline(always)] fn canonical_#{owner}_method(h:u32)->u32{match h{"
        aliases.each do |alias_name, canonical_name|
          body << "#{fnv1a(alias_name)}=>#{fnv1a(canonical_name)}, // #{alias_name} -> #{canonical_name}"
        end
        body << "_=>h}}"
      end
      body.join("\n") + "\n"
    end
  end
end
