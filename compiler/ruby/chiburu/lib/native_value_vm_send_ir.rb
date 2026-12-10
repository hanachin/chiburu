# frozen_string_literal: true
require_relative 'native_folded_recipe_ir'

module ChiburuPrototype
  module NativeValueVmSendIR
    module_function

    # Apply NativeValueRuntime's vm_send semantics to an unbound structural
    # function record before the folded template writer emits WAT.
    def transform(record,generator)
      raise ModuleIR::Invalid,'expected vm_send folded function' unless record['kind']=='function' && record['id']=='vm_send'
      body=record.fetch('body')
      lookup=->(n) { n['op']=='local_set' && n.fetch('arguments',[])==['id'] && node_equal?(n.fetch('children',[]).first,lookup_expression) }
      body,lookup_found=insert_after(body,lookup,array_equality_arm(generator))
      raise ModuleIR::Invalid,'native Array equality lookup structural site changed' if generator.instance_variable_get(:@core_array_equal_irep) && !lookup_found
      body,normalize_found=rewrite_normalization(body,generator)
      raise ModuleIR::Invalid,'native argument normalization structural site changed' unless normalize_found
      record.merge('body'=>body)
    end

    def rewrite_normalization(nodes,generator)
      expected=node('if',children:[node('i32_lt_s',children:[get('argc'),c32(0)])],bodies:[[
        node('local_set',['argc'],children:[call('vm_positional_count',get('argc'))])
      ]])
      replacement=expected.merge('children'=>[
        node('i32_and',children:[expected.dig('children',0),node('i32_eqz',children:[retain_hash_keyword_array?(generator)])])
      ])
      replace_first(nodes,->(n){node_equal?(n,expected)},replacement)
    end

    def retain_hash_keyword_array?(generator)
      node('i32_and',children:[
        node('i32_eq',children:[get('kind'),c32(11)]),
        node('i32_and',children:[
          node('i32_eq',children:[get('name'),c32(generator.instance_variable_get(:@symbol_ids).fetch('[]'))]),
          call('vm_class_descendant',node('i32_load',[32,4],children:[get('p')]),c32(generator.hash_class))
        ])
      ])
    end

    def array_equality_arm(generator)
      irep=generator.instance_variable_get(:@core_array_equal_irep)
      return nil unless irep
      condition=node('i32_and',children:[
        node('i32_eq',children:[call('vm_kind',get('self')),c32(2)]),
        node('i32_and',children:[
          node('i32_eq',children:[get('name'),c32(generator.instance_variable_get(:@symbol_ids).fetch('=='))]),
          node('i32_eq',children:[get('id'),c32(irep)])
        ])
      ])
      bad_arity=node('if',children:[node('i32_ne',children:[call('vm_positional_count',get('argc')),c32(1)])],bodies:[[
        node('return',children:[c32(1),call('vm_error',c32(generator.argument_error_class)),c64(0)])
      ]])
      node('if',children:[condition],bodies:[[bad_arity,
        node('return',children:[call('vm_collection_equal',get('self'),node('i64_load',[0,8],children:[get('argv')]),c32(0),get('parent'))])
      ]])
    end

    def lookup_expression
      call('vm_lookup',call('vm_class',get('self')),get('name'))
    end

    def replace_first(nodes,predicate,replacement)
      output=[];found=false
      nodes.each do |n|
        if !found && predicate.call(n)
          output<<replacement;found=true
        else
          children,child_found=replace_first(n.fetch('children',[]),predicate,replacement) unless found
          found ||= child_found if child_found
          bodies=n.fetch('bodies',[]).map do |body|
            if found
              body
            else
              transformed,body_found=replace_first(body,predicate,replacement)
              found ||= body_found
              transformed
            end
          end
          output<<n.merge('children'=>children||n.fetch('children',[]),'bodies'=>bodies)
        end
      end
      [output,found]
    end

    def insert_after(nodes,predicate,addition)
      return [nodes,false] unless addition
      output=[];found=false
      nodes.each do |n|
        if !found && predicate.call(n)
          output<<n<<addition;found=true
        else
          children,found=insert_after(n.fetch('children',[]),predicate,addition) unless found
          bodies=n.fetch('bodies',[]).map do |body|
            if found
              body
            else
              transformed,found=insert_after(body,predicate,addition)
              transformed
            end
          end
          output<<n.merge('children'=>children||n.fetch('children',[]),'bodies'=>bodies)
        end
      end
      [output,found]
    end

    def node_equal?(a,b) = a==b
    def node(op,args=[],children:[],bodies:[],results:[]) = {'op'=>op.to_s,'arguments'=>args,'children'=>children,'bodies'=>bodies,'results'=>results}
    def get(name) = node('local_get',[name])
    def c32(value) = node('i32_const',[value])
    def c64(value) = node('i64_const',[value])
    def call(name,*children) = node('call',[name],children:children)
  end
end
