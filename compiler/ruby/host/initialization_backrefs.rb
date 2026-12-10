# frozen_string_literal: true
# The Ruby implementation of String#=~ delegates to Regexp#=~. These two
# installed core frames implement one Ruby-visible operation: publish its
# MatchData in the caller's lexical scope, including callers inside blocks.
module ChiburuWIT
  module InitializationBackrefs
    def dispatch(receiver, name, arguments, record, ins, block: nil, keywords: [])
      value = super
      if name == '__chiburu_backref_set' && (@initializer_frames || []).length >= 3
        frames = @initializer_frames
        builtin = [['Regexp#=~', frames[-1]], ['String#=~', frames[-2]]].all? do |key, frame|
          frame[:method_entry_key] == key && @installed_core_methods&.[](key) == frame[:id]
        end
        # A user-defined primitive must retain its own behavior.
        owner = source_loader_method_lookup_owner(receiver)
        custom = definition_ancestors(owner).any? { |candidate| @methods.key?(candidate + '#' + name) || @method_native_aliases.key?(candidate + '#' + name) }
        if builtin && !custom
          @initializer_backrefs[frames[-3][:backref_owner]] = value
        end
      end
      value
    end
  end
end
ChiburuPrototype::RubyIR::InitializationVM.prepend(ChiburuWIT::InitializationBackrefs)
