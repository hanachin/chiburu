# frozen_string_literal: true
require_relative '../chiburu/lib/module_assembly_ir'

module ChiburuWIT
  # Delay native Function construction until a complete module's direct-call
  # graph is known. All IREP fields, imports, globals, data and table elements
  # stay roots. This does not select Ruby bodies or change memory layout.
  module NativeFieldDemand
    IR=ChiburuPrototype::ModuleIR
    KEY=:chiburu_wit_native_field_demand
    INITIALIZE=IR::AssemblyField.instance_method(:initialize)
    OPS=IR::Instruction::SUPPORTED.map(&:to_s).freeze
    def self.current = Thread.current[KEY]
    class Session
      attr_reader :stats
      def initialize
        @stats={'deferred'=>0,'materialized'=>0,'skipped_ids'=>[], 'fallbacks'=>[],
          'rule'=>'direct calls only; every nondeferred field and exported/unnamed native function is a root; memory layout unchanged'}
      end
      def within
        previous=Thread.current[KEY];Thread.current[KEY]=self
        yield
      ensure
        Thread.current[KEY]=previous
      end
      def calls(nodes, targets)
        raise IR::Invalid,'native demand requires bound nodes' unless nodes.is_a?(Array)
        nodes.each do |node|
          raise IR::Invalid,'native demand requires a known instruction' unless node.is_a?(Hash) && OPS.include?(node['op'])
          raise IR::Invalid,'indirect native demand needs full materialization' if node['op']=='call_indirect'
          if node['op']=='call'
            args=node.fetch('arguments')
            raise IR::Invalid,'native demand requires a semantic call ID' unless args.size==1 && args[0].is_a?(String) && !args[0].empty?
            targets<<args[0]
          end
          calls(node.fetch('children',IR::EMPTY_ARRAY),targets)
          node.fetch('bodies',IR::EMPTY_ARRAY).each{|body|calls(body,targets)}
        end
        targets
      end
      def select(fields)
        deferred=fields.select{|f|f.instance_variable_get(:@native_demand_session).equal?(self)}
        return fields if deferred.empty?
        edges={};roots=[];known={}
        fields.each do |field|
          if field.instance_variable_get(:@native_demand_session).equal?(self)
            value=field.value;id=value.fetch('id');key=[:function,id]
            raise IR::Invalid,"duplicate module definition #{key}" if known[key]
            known[key]=true
            edges[id]=calls(value.fetch('body'),[])
            roots<<id if id.start_with?('__native_export_') || !value.fetch('exports',IR::EMPTY_ARRAY).empty?
          else
            if (owner=field.instance_variable_get(:@native_demand_session))
              owner.materialize(field)
            end
            definition=field.definition;key=[definition.kind,definition.id]
            raise IR::Invalid,"duplicate module definition #{key}" if known[key]
            known[key]=true
            if definition.is_a?(IR::Function)
              structure=IR.function_structure(definition)
              raise IR::Invalid,'indirect typed demand needs full materialization' if structure.fetch(:indirect_call)
              edges[definition.id]=structure.fetch(:references).select{|r|r.kind==:function}.map(&:id)
              roots<<definition.id # Preserve the complete IREP executable partition.
            elsif definition.is_a?(IR::Table)
              roots.concat(definition.elements.map(&:id))
            end
          end
        end
        edges.each_value{|ids|ids.each{|id|raise IR::Invalid,"unresolved native demand function #{id}" unless known[[:function,id]]}}
        seen={};queue=roots.uniq
        until queue.empty?
          id=queue.pop;next if seen[id];seen[id]=true;queue.concat(edges.fetch(id,IR::EMPTY_ARRAY))
        end
        fields.reject do |field|
          skip=field.instance_variable_get(:@native_demand_session).equal?(self) && !seen[field.value.fetch('id')]
          @stats['skipped_ids']<<field.value.fetch('id') if skip
          skip
        end
      rescue IR::Invalid,KeyError,TypeError => error
        # Unsupported syntax always takes the original construction/validator.
        @stats['fallbacks']<<error.message
        fields
      end
      def materialize(field)
        return field unless field.instance_variable_get(:@native_demand_session).equal?(self)
        field.instance_variable_set(:@native_demand_session,nil)
        NativeFieldDemand::INITIALIZE.bind_call(field,:native,field.value,**field.options)
        @stats['materialized']+=1
        field
      end
    end
    # The final field uses the unchanged, audited instance implementation.
    # A private generation scope owns placeholders until Assembly construction.
    module FieldFactory
      def new(style,value,definition:nil,**options)
        session=NativeFieldDemand.current
        return super unless session && style==:native && definition.nil? && value.is_a?(Hash) && value['kind']=='function'
        field=allocate
        field.instance_variable_set(:@style,style)
        # Keep the render-cache key identical before and after materialization.
        field.instance_variable_set(:@value,IR.freeze_copy(value))
        field.instance_variable_set(:@options,IR.freeze_copy(options))
        field.instance_variable_set(:@definition,nil)
        field.instance_variable_set(:@native_demand_session,session)
        session.stats['deferred']+=1
        field
      end
    end
    module Assemblies
      def initialize(fields)
        if (session=NativeFieldDemand.current)
          fields=session.select(fields)
          fields.each do |field|
            owner=field.instance_variable_get(:@native_demand_session)
            owner.materialize(field) if owner
          end
        end
        super(fields)
      end
    end
    IR::AssemblyField.singleton_class.prepend(FieldFactory)
    IR::Assembly.prepend(Assemblies)
  end
end
