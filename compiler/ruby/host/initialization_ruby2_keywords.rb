# frozen_string_literal: true
# Correct initialization-time forwarding eligibility without changing the
# pinned request-VM contract. Required/optional/post positional arguments do
# not make a rest-argument method ineligible for Module#ruby2_keywords.
module ChiburuWIT
  module InitializationRuby2Keywords
    def dispatch(receiver, name, arguments, record, ins, block: nil, keywords: [])
      object = core_object(receiver)
      return super unless name == 'ruby2_keywords' && object && object['kind'] == 'ClassRef'
      lookup = source_loader_method_lookup_owner(receiver)
      owner, = source_loader_method_owner(lookup, name)
      return super unless owner == 'Module' && !@methods.key?('Module#ruby2_keywords') && !@method_native_aliases.key?('Module#ruby2_keywords')

      core_error('ArgumentError', 'wrong number of arguments') if arguments.empty?
      core_error('ArgumentError', 'no keywords accepted') unless keywords.empty?
      if ins && %w[SEND SEND0 SENDB].include?(ins[:op]) && !@definition_private_send
        core_error('NoMethodError', "private method `ruby2_keywords' called for #{definition_class_module_text(object['name'])}")
      end
      declaring = object['name']
      arguments.each do |argument|
        selector = method_value_selector(argument, record, ins)
        key = declaring + '#' + selector
        unless definition_ancestors(declaring).any? { |candidate| @methods.key?(candidate + '#' + selector) || @method_native_aliases.key?(candidate + '#' + selector) || native_method_defined_at?(candidate, selector) }
          core_error('NameError', "undefined method `#{selector}' for class '#{definition_class_module_text(declaring)}'")
        end
        unless @methods.key?(key)
          warn("Skipping set of ruby2_keywords flag for #{selector} (can only set in method defining module)")
          next
        end
        enter = @rite.records.fetch(@methods.fetch(key))[:instructions].first
        spec = enter && enter[:op] == 'ENTER' ? ChiburuPrototype::ClosureValues::PositionalEntry.decode(enter[:args].first) : nil
        unless spec && spec[:rest].positive? && spec.values_at(:keywords, :keyword_rest).all?(&:zero?)
          warn("Skipping set of ruby2_keywords flag for #{selector} (method accepts keywords or does not accept argument splat)")
          next
        end
        @method_ruby2_keywords[key] = true
        token = @method_definition_tokens[key]
        @method_definition_tokens.each { |candidate, value| @method_ruby2_keywords[candidate] = true if value == token } if token
      end
      nil
    end
  end
end
ChiburuPrototype::RubyIR::InitializationVM.prepend(ChiburuWIT::InitializationRuby2Keywords)
