# frozen_string_literal: true
require_relative 'program'
module ChiburuPrototype
 module RubyIR
  # Only the input/output codec uses JSON. Executor records use symbol keys;
  # Program owns the same vocabulary with string keys and immutable values.
  module RuntimeImport
   def self.copy(value, depth=0)
    case value
    when Hash
     raise JSON::NestingError, 'nesting of 100 is too deep' if depth>=100
     value.to_h { |key,child| [string(key.to_s),copy(child,depth+1)] }.freeze
    when Array
     raise JSON::NestingError, 'nesting of 100 is too deep' if depth>=100
     value.map { |child| copy(child,depth+1) }.freeze
    when String then string(value)
    when Symbol then string(value.to_s)
    when Float
     raise JSON::GeneratorError, 'non-finite runtime number' unless value.finite?
     value
    when Integer,TrueClass,FalseClass,NilClass then value
    else raise Invalid,"unsupported runtime value #{value.class}"
    end
   end
   def self.string(value)
    result=value.encoding==Encoding::UTF_8 ? value.dup : value.encode(Encoding::UTF_8)
    raise JSON::GeneratorError,'invalid runtime string encoding' unless result.valid_encoding?
    result.freeze
   end
  end
  class Program
   def self.from_runtime(value, previous:nil)
    owned=RuntimeImport.copy(value)
    return previous if previous && previous.snapshot==owned
    if previous
     removed=previous.functions.keys-owned.fetch('ireps').map { |record| record.fetch('id') }
     %w[methods core_methods].each do |key|
      map=owned[key]
      raise Invalid,'removed IREP still referenced by method map' if map.is_a?(Hash) && map.values.any? { |id| removed.include?(id) }
     end
     owned=owned.to_h do |key,child|
      if key=='ireps'
       child=child.map { |record| prior=previous.functions[record['id']];prior && prior.record==record ? prior.record : record }.freeze
      elsif previous.snapshot[key]==child && previous.snapshot.key?(key)
       child=previous.snapshot[key]
      end
      [key,child]
     end.freeze
    end
    allocate.tap { |program| program.send(:initialize_owned,owned,previous:previous) }
   end
  end
  # Mutable compilation image, private until publish. Field values are borrowed
  # from the executor; publish owns them exactly once. Never expose this draft
  # to analyses. IDs and object graph references have their existing meanings.
  class InitializationImage
   def initialize(fields); @fields=fields; end
   def fields; @fields; end
   def [](key); @fields[key]; end
   def []=(key,value); @fields[key]=value; end
   def fetch(*args,&block); @fields.fetch(*args,&block); end
   def key?(key); @fields.key?(key); end
   def merge(fields); self.class.new(@fields.merge(fields)); end
   def detached; self.class.new(Marshal.load(Marshal.dump(@fields))); end
   def publish(previous:nil); Program.from_runtime(@fields,previous:previous); end
  end
 end
end
