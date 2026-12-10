# frozen_string_literal: true
require_relative 'native_folded_recipe_ir'

module ChiburuPrototype
  # Structural equivalent of VmObjectParity's vm_send edits. This runs on the
  # folded recipe before the final writer, so no generated WAT is inspected.
  module ObjectVmSendIR
    module_function

    def transform(record, generator)
      raise ModuleIR::Invalid, 'expected folded vm_send record' unless record['kind']=='function' && record['id']=='vm_send'
      result=Marshal.load(Marshal.dump(record))
      result['locals'] ||= []
      add_local(result,'allow_private','i32')
      add_local(result,'missing_reason','i32')
      body=result.fetch('body')

      # vm_lookup(vm_class(self), name) -> object dispatch lookup, including
      # the one-shot native-only and missing-method sentinel handling.
      lookup=node('local_set',['id'],children:[call('vm_lookup',call('vm_object_dispatch_class',get('self')),get('name'))])
      first=body.index { |n| n['op']=='local_set' && n['arguments']==['id'] }
      raise ModuleIR::Invalid,'vm_send initial lookup site missing' unless first
      prelude=[
        node('local_set',['missing_reason'],children:[gget('vm_object_missing_reason')]),
        gset('vm_object_missing_reason',c32(0)),
        node('local_set',['allow_private'],children:[gget('vm_object_allow_private')]),
        gset('vm_object_allow_private',c32(0))
      ]
      actual_lookup=node('if',children:[gget('vm_object_native_only')],bodies:[[ 
        gset('vm_object_native_only',c32(0)),node('local_set',['id'],children:[c32(-1)])
      ],[
        node('local_set',['id'],children:[call('vm_lookup',call('vm_object_dispatch_class',get('self')),get('name'))])
      ]])
      body[first]=actual_lookup
      body.insert(first,*prelude)
      conversion=block_conversion(generator)
      body.insert(first+prelude.length,*conversion)
      lookup_else=node('if',children:[eq32(get('id'),c32(-3))],bodies:[[node('local_set',['name'],children:[gget('vm_found_name')])]])
      missing=node('if',children:[eq32(get('id'),c32(-2))],bodies:[[node('return',children:[call('vm_object_missing_send',get('self'),get('name'),get('argv'),get('argc'),get('parent'),get('block'),get('missing_reason'))])]])
      body.insert(first+prelude.length+conversion.length+1,lookup_else,missing)

      # Method execution records owner/name/body so Ruby method bodies preserve
      # visibility and lexical-super metadata.
      replace_deep!(body, ->(n){ n['op']=='call' && n['arguments']==['vm_exec'] &&
        n['children'].length==7 && n.dig('children',1,'arguments')==['self'] },
        call('vm_object_exec_method',get('id'),get('self'),get('argv'),get('argc'),get('block'),
          gget('vm_found_owner'),gget('vm_found_name'),gget('vm_found_body')))
      replace_deep!(body, ->(n){ n['op']=='call' && n['arguments']==['vm_exec'] && n['children'].length==7 && n.dig('children',1,'arguments')==['v'] },
        call('vm_object_exec_method',get('id'),get('v'),get('argv'),get('argc'),get('block'),
          gget('vm_found_owner'),gget('vm_found_name'),gget('vm_found_body')))

      # Proc-like block conversion and method-visibility gate are positioned
      # before the ordinary builtin splice, matching the original tail edits.
      builtin_index=body.index { |n| n['splice']=='builtins' }
      raise ModuleIR::Invalid,'vm_send builtin splice missing' unless builtin_index
      body.insert(builtin_index,native_visibility_guard)
      dispatch_index=body.index { |n| n['op']=='if' && n.dig('children',0,'op')=='i32_ge_s' && n.dig('children',0,'children',0,'arguments')==['id'] }
      raise ModuleIR::Invalid,'vm_send ordinary invocation guard site missing' unless dispatch_index
      body.insert(dispatch_index,attribute_dispatch,visibility_guard(generator))

      # The old generic missing-method return and fallback are both routed
      # through Object's missing-send protocol.
      replace_deep!(body, ->(n){ n['op']=='return' && n.fetch('children',[]).any? { |child| child['op']=='call' && child['arguments']==['vm_missing_exception'] } },
        node('return',children:[call('vm_object_missing_send',get('self'),get('name'),get('argv'),get('argc'),get('parent'),get('block'),get('missing_reason'))]))
      result.merge('body'=>body)
    end

    def block_conversion(generator)
      to_proc=generator.instance_variable_get(:@symbol_ids)['to_proc']
      return [] unless to_proc
      error=generator.type_error_class
      condition=node('i32_and',children:[ne64(get('block'),c64(0)),node('i32_and',children:[
        ne32(call('vm_kind',get('block')),c32(10)),ne32(call('vm_kind',get('block')),c32(14))])])
      lookup=call('vm_lookup',call('vm_object_dispatch_class',get('block')),c32(to_proc))
      bad=node('if',children:[node('i32_and',children:[
        node('i32_or',children:[eq32(lookup,c32(-1)),eq32(lookup,c32(-2))]),
        node('i32_and',children:[ne64(node('i64_and',children:[get('block'),c64(7)]),c64(3)),ne32(call('vm_kind',get('block')),c32(20))])
      ])],bodies:[[node('return',children:[c32(1),call('vm_error',c32(error)),c64(0)])]])
      converted=[
        node('call', ['vm_send'], children:[get('block'),c32(to_proc),c32(0),c32(0),get('parent'),c64(0)]),
        node('local_set',['t']),node('local_set',['v']),node('local_set',['s']),
        node('if',children:[get('s')],bodies:[[node('return',children:[get('s'),get('v'),get('t')])]]),
        node('if',children:[node('i32_and',children:[ne32(call('vm_kind',get('v')),c32(10)),ne32(call('vm_kind',get('v')),c32(14))])],bodies:[[node('return',children:[c32(1),call('vm_error',c32(error)),c64(0)])]]),
        node('local_set',['block'],children:[get('v')])
      ]
      [node('if',children:[condition],bodies:[[bad,*converted]])]
    end

    def visibility_guard(generator)
      # Visibility is stored in globals by vm_lookup. The private-send escape
      # and protected-descendant test mirror VmObjectParity's former guard.
      protected=node('i32_and',children:[ne64(gget('vm_method_self'),c64(0)),node('i32_and',children:[
        call('vm_object_class_below',call('vm_object_dispatch_class',gget('vm_method_self')),gget('vm_found_owner')),
        call('vm_object_class_below',call('vm_object_dispatch_class',get('self')),gget('vm_found_owner'))
      ])])
      denied=node('i32_and',children:[node('i32_eqz',children:[get('allow_private')]),node('i32_or',children:[
        eq32(gget('vm_found_visibility'),c32(1)),
        node('i32_and',children:[eq32(gget('vm_found_visibility'),c32(2)),node('i32_eqz',children:[protected])])
      ])])
      node('if',children:[denied],bodies:[[node('return',children:[c32(1),call('vm_missing_exception_reason',get('name'),get('argv'),get('argc'),get('self'),gget('vm_found_visibility')),c64(0)])]])
    end

    def attribute_dispatch
      node('if',children:[node('i32_or',children:[eq32(get('id'),c32(-4)),eq32(get('id'),c32(-5))])],bodies:[[node('return',children:[call('vm_object_attribute',get('self'),gget('vm_found_body'),get('id'),get('argv'),get('argc'))])]])
    end

    def native_visibility_guard
      protected=node('i32_and',children:[ne64(gget('vm_method_self'),c64(0)),node('i32_and',children:[
        call('vm_object_class_below',call('vm_object_dispatch_class',gget('vm_method_self')),gget('vm_found_owner')),
        call('vm_object_class_below',call('vm_object_dispatch_class',get('self')),gget('vm_found_owner'))
      ])])
      denied=node('i32_and',children:[eq32(get('id'),c32(-3)),node('i32_and',children:[node('i32_eqz',children:[get('allow_private')]),node('i32_or',children:[
        eq32(gget('vm_found_visibility'),c32(1)),node('i32_and',children:[eq32(gget('vm_found_visibility'),c32(2)),node('i32_eqz',children:[protected])])
      ])])])
      node('if',children:[denied],bodies:[[node('return',children:[c32(1),call('vm_missing_exception_reason',get('name'),get('argv'),get('argc'),get('self'),gget('vm_found_visibility')),c64(0)])]])
    end

    def transform_class_text!(nodes,generator)
      nodes.each_with_index do |n,i|
        next unless n.is_a?(Hash) && n['op']=='local_set' && n['arguments']==['kind'] && n.dig('children',0,'arguments')==['vm_kind'] && n.dig('children',0,'children',0,'arguments')==['v']
        branch=nodes[(i+1)..].find { |item| item.is_a?(Hash) && item['op']=='if' && item.dig('children',0,'op')=='i32_eq' && item.dig('children',0,'children',1,'arguments')==[11] }
        next unless branch && branch.dig('bodies',0,0,'op')=='return'
        flags=call('vm_object_class_flags',node('i32_load',[32,4],children:[node('i32_wrap_i64',children:[get('v')])]))
        branch['bodies'][0][0]['children']=[node('select',children:[c32(generator.cid('Module')),c32(generator.cid('Class')),node('i32_and',children:[flags,c32(1)])])]
        return
      end
      raise ModuleIR::Invalid,'vm_send class text structural site missing'
    end

    def replace_deep!(nodes,predicate,replacement)
      nodes.each_with_index do |n,i|
        next unless n.is_a?(Hash)
        if predicate.call(n)
          nodes[i]=replacement
          return true
        end
        return true if replace_deep!(n.fetch('children',[]),predicate,replacement)
        n.fetch('bodies',[]).each { |body| return true if replace_deep!(body,predicate,replacement) }
      end
      false
    end
    def contains?(n,id) = n.is_a?(Hash) && (n['op']=='call' && n['arguments']==[id] || n.fetch('children',[]).any?{|x|contains?(x,id)} || n.fetch('bodies',[]).flatten.any?{|x|contains?(x,id)})
    def add_local(record,name,type)
      return if record['locals'].any?{|pair|pair[0]==name}
      index=record['locals'].index { |pair| pair[0]=='id' } || 0
      record['locals'].insert(index,[name,type])
    end
    def global_name(name) = name.to_s
    def node(op,args=[],children:[],bodies:[],results:[]) = {'op'=>op.to_s,'arguments'=>args,'children'=>children,'bodies'=>bodies,'results'=>results}
    def get(n)=node('local_get',[n]); def c32(n)=node('i32_const',[n]); def c64(n)=node('i64_const',[n])
    def call(name,*children,args:nil) = node('call',args||[name],children:children)
    def gget(name)=node('global_get',[name]); def gset(name,value)=node('global_set',[name],children:[value])
    def eq32(a,b)=node('i32_eq',children:[a,b]); def ne32(a,b)=node('i32_ne',children:[a,b]); def ne64(a,b)=node('i64_ne',children:[a,b])
  end
end
