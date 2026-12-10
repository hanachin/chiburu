# frozen_string_literal: true
require_relative 'program'
require_relative '../chiburu/lib/opcode_register_effects'
require 'set'

module ChiburuPrototype
  module RubyIR
    # Flow-insensitive may-dependencies. They are deliberately independent of
    # observed execution and are NOT a deletion certificate. All possible writes
    # to a read register are retained, including loop-carried writes. Unknown
    # instructions read/write the entire frame and world through shared hubs.
    # Branch and handler dependencies are conservative (whole-function control).
    class DependencyGraph
      VERSION = 'ruby-ir-dependencies-v1'
      attr_reader :program, :functions, :reused_functions
      CONTROL = %w[JMP JMPIF JMPNOT JMPNIL JMPUW ENTER RETURN RETURN_BLK BREAK RETSELF RETNIL RETTRUE RETFALSE STOP].freeze
      def initialize(program, previous: nil)
        raise Invalid, 'Program required' unless program.instance_of?(Program)
        @program=program
        @semantic_binding=self.class.semantic_binding
        @functions={}; @reused_functions=0
        program.functions.each do |id,function|
          prior=previous&.functions&.[](id)
          if prior && prior.fetch('digest')==function.digest && previous.instance_variable_get(:@semantic_binding)==@semantic_binding
            @functions[id]=prior
            @reused_functions+=1
          else
            @functions[id]=build(function)
          end
        end
        @functions.freeze
        freeze
      end
      def self.semantic_binding
        mod=OpcodeRegisterEffects
        names=(mod.singleton_class.instance_methods(false)+mod.singleton_class.private_instance_methods(false)).uniq.sort
        methods=names.map{|name|mod.method(name)}
        [VERSION, Digest::SHA256.file(__FILE__).hexdigest,
         Digest::SHA256.file(File.expand_path('../chiburu/lib/opcode_register_effects.rb',__dir__)).hexdigest,
         methods, mod::TABLE, mod::FORMATS, mod::ARITIES].freeze
      end
      def build(function)
        edges=Hash.new{|h,k|h[k]=Set.new}; reasons={}; unresolved=[]
        prefix=function.id; control=prefix+'/control'; world=prefix+'/world'
        unknown=prefix+'/unknown-writes'; all_defs=prefix+'/all-definitions'
        entry=prefix+'/entry'
        function.instructions.each do |instruction|
          id=instruction.id; effect=OpcodeRegisterEffects.describe(function.record,instruction.record)
          edges[id] << control
          edges[all_defs] << id
          edges[control] << id if CONTROL.include?(instruction.opcode)
          if effect.known
            effect.reads.each do |reg|
              slot=prefix+'/register/'+reg.to_s
              edges[id] << slot; edges[slot] << entry; edges[slot] << unknown
            end
            effect.writes.each{|reg|edges[prefix+'/register/'+reg.to_s] << id}
            edges[id] << world if instruction.opcode=='GETUPVAR' || effect.may_raise || effect.may_callback || effect.may_mutate_world
          else
            edges[id] << all_defs
            edges[id] << world
            edges[unknown] << id
            unresolved << {'instruction'=>id,'reason'=>effect.reason,'obligation'=>'resolve receiver/arguments and world effects before narrowing'}
          end
          reasons[id]={'opcode'=>instruction.opcode,'effect_known'=>effect.known}
        end
        # Exceptions/ensure/non-local exits may observe any pending definition.
        edges[control] << all_defs unless function.record.fetch('catch_handlers',[]).empty?
        edges[world] << 'snapshot/world'
        function.record.fetch('children',[]).each{|child|edges[world] << "irep/#{child}/all-definitions"}
        RubyIR.copy({'digest'=>function.digest,'edges'=>edges.transform_values{|v|v.to_a.sort},'reasons'=>reasons,'unresolved'=>unresolved})
      end
      # One hub avoids materializing instruction_count * snapshot_field_count
      # edges. Metadata contains constants, inheritance, methods, saved Procs,
      # environment and Host contracts; no part is discharged by observation.
      def dependencies(node)
        if node=='snapshot/world'
          return program.snapshot.keys.sort.map{|name|'snapshot/'+name} + functions.keys.sort.map{|id|"irep/#{id}/all-definitions"}
        end
        match=/\Airep\/(\d+)\//.match(node)
        return [] unless match
        functions.fetch(Integer(match[1])).fetch('edges').fetch(node,[])
      end
      def backward_slice(seeds)
        raise Invalid, 'dependency semantics changed' unless @semantic_binding==self.class.semantic_binding
        seeds.each do |id|
          raise Invalid, 'unknown slicing seed' unless program.instructions.key?(id)
        end
        seen=Set.new; pending=seeds.dup
        until pending.empty?
          node=pending.pop
          next unless seen.add?(node)
          dependencies(node).each{|dep|pending << dep unless seen.include?(dep)}
        end
        RubyIR.copy({'nodes'=>seen.to_a.sort,'seeds'=>seeds.uniq.sort,
          'program_digest'=>program.digest,'deletion_authority'=>false,
          'precision'=>'flow_insensitive_may_dependencies; unknown world retains whole program',
          'unresolved'=>functions.values.flat_map{|f|f.fetch('unresolved')}.select{|r|seen.include?(r['instruction'])}})
      end
      def summary
        {'version'=>VERSION,'program_digest'=>program.digest,'functions'=>functions.length,
         'reused_functions'=>reused_functions,'edges'=>functions.values.sum{|f|f['edges'].values.sum(&:length)},
         'unresolved'=>functions.values.sum{|f|f['unresolved'].length},'deletion_authority'=>false}
      end
    end
  end
end
