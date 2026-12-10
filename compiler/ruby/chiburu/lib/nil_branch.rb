# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    # JMPNIL tests nil only. False follows the non-nil edge.
    def refine_nil_edge!(last,is_nil,facts,domain)
      return if last['op']!='JMPNIL' || is_nil.nil?
      register=last.fetch('args').first
      types,identity=facts.fetch(register)
      narrowed=types.refine({kind: :nil},is_nil)
      return false if narrowed.atoms.empty?
      value=domain[:capture_values] && domain[:capture_values][register]
      if value && !value.literals.empty? && value.expressions.all?{|e|e.key?('literal')}
        return false unless value.literals.any?{|literal|literal.nil? == is_nil}
      end
      facts.each do |reg,(type,id)|
        next unless id==identity
        facts[reg]=[type.refine({kind: :nil},is_nil),id]
      end
      true
    end
  end
end
