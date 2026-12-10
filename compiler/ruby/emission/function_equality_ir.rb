# frozen_string_literal: true
module ChiburuPrototype
  module FunctionEqualityIR
    module_function
    def equal?(left, right)
      unless left.instance_of?(ModuleIR::Function) && right.instance_of?(ModuleIR::Function) && !left.import && !right.import
        raise ModuleIR::Invalid, 'implemented functions required'
      end
      values_equal?(left.params, right.params) && values_equal?(left.results, right.results) &&
        values_equal?(left.locals, right.locals) && bodies_equal?(left.body, right.body)
    end
    def bodies_equal?(left, right)
      return false unless left.length == right.length
      i = 0
      while i < left.length
        a, b = left[i], right[i]
        return false unless values_equal?(a.op, b.op) && values_equal?(a.results, b.results) &&
          arguments_equal?(a.arguments, b.arguments) && a.bodies.length == b.bodies.length
        j = 0
        while j < a.bodies.length
          return false unless bodies_equal?(a.bodies[j], b.bodies[j])
          j += 1
        end
        i += 1
      end
      true
    end
    def arguments_equal?(left, right)
      return false unless left.length == right.length
      i = 0
      while i < left.length
        a, b = left[i], right[i]
        if a.is_a?(ModuleIR::Ref) && b.is_a?(ModuleIR::Ref)
          return false unless values_equal?(a.kind, b.kind) && values_equal?(a.id, b.id)
        elsif a.is_a?(ModuleIR::Ref) || b.is_a?(ModuleIR::Ref)
          return false unless values_equal?(a.is_a?(ModuleIR::Ref) ? [a.kind,a.id] : a,
            b.is_a?(ModuleIR::Ref) ? [b.kind,b.id] : b)
        else
          return false unless values_equal?(a, b)
        end
        i += 1
      end
      true
    end
    def values_equal?(a, b)
      if a.is_a?(Array) && b.is_a?(Array)
        return false unless a.length == b.length
        i = 0
        while i < a.length
          return false unless values_equal?(a[i], b[i])
          i += 1
        end
        true
      elsif a.is_a?(Symbol) && b.is_a?(Symbol)
        a == b
      elsif (a.is_a?(String) || a.is_a?(Symbol)) && (b.is_a?(String) || b.is_a?(Symbol))
        a.to_s == b.to_s
      elsif a.class == b.class && (a.is_a?(Integer) || a.nil? || a.equal?(true) || a.equal?(false))
        a == b
      else
        JSON.generate(a, max_nesting:false) == JSON.generate(b, max_nesting:false)
      end
    end
  end
end
