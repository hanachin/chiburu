# frozen_string_literal: true
require_relative 'argument_prefix_relations'
require_relative 'closure_values'

module ChiburuPrototype
  # Pure, invocation-local transfer. No union over observed callers is used
  # as a global method contract. The existing prefix proves at most two slots.
  module FixedRequiredSymbolFlow
    module_function

    def input(record, context)
      return unless record.is_a?(Hash) && context.is_a?(Hash) && context['keywords'] == 'none'
      instructions = record['instructions']
      return unless instructions.is_a?(Array) && !instructions.empty? &&
        instructions.all? { |i| i.is_a?(Hash) } && instructions.count { |i| i['op'] == 'ENTER' } == 1
      enter = instructions.first
      args = enter['args']
      return unless enter['op'] == 'ENTER' && enter['pc'] == 0 && args.is_a?(Array) && args.one? &&
        args[0].is_a?(Integer) && args[0].between?(0, 0xffffff)
      spec = ClosureValues::PositionalEntry.decode(args[0])
      return unless spec.values_at(:optional, :rest, :post, :keywords, :keyword_rest, :no_block).all?(&:zero?)
      count = spec[:required]
      locals = record['nlocals']; regs = record['nregs']
      return unless count.positive? && locals.is_a?(Integer) && regs.is_a?(Integer) &&
        locals <= regs && count + spec[:block] < locals
      slots = [context, ArgumentPrefixRelations.following(context)].take(count).map do |slot|
        names = slot && slot['present'] == true && ArgumentPrefixRelations.symbol(slot['names'])
        names ? names.names.to_a.sort : nil
      end
      {'required_count'=>count, 'slots'=>slots}.freeze
    rescue StandardError
      nil
    end

    def compute(input)
      input.fetch('slots').each_with_index.each_with_object({}) do |(names, index), facts|
        facts[index + 1] = names if names
      end
    end

    def facts(rows)
      rows.to_h do |register, names|
        [register, MethodEntryNameFlow::SymbolNameSet.new(
          names: names.map { |name| name.dup.freeze }.to_set.freeze).freeze]
      end.freeze
    end
  end
end
