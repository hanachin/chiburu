# frozen_string_literal: true
require_relative 'native_value_templates_ir'
require_relative 'coroutine_ir'

module ChiburuPrototype
  # Structural equivalent of EnumeratorContinuation's edits to native-value
  # runtime functions. All edits address folded function records and nodes.
  module EnumeratorContinuationRuntimeIR
    module_function

    TEMPLATE=NativeValueTemplatesIR::TEMPLATE

    def write(constants:,symbol_ids:,targets:,enum_runtime:,custom_descriptors:)
      fields=fields(constants:constants,symbol_ids:symbol_ids,targets:targets,
        enum_runtime:enum_runtime,custom_descriptors:custom_descriptors)
      ModuleIR::NativeFoldedRecipeIR::Template.new('schema'=>'chiburu.native-folded-ir','version'=>1,
        'fields'=>fields).bind.write_fields
    end

    # Return recipe fields for composition with the other native-value
    # sequence providers before the shared folded template is written.
    def fields(constants:,symbol_ids:,targets:,enum_runtime:,custom_descriptors:)
      bound_fields(constants:constants,symbol_ids:symbol_ids,targets:targets,
        enum_runtime:enum_runtime,custom_descriptors:custom_descriptors).map do |field|
        case field['id']
        when 'vm_native_hash_send' then replace_hash_iteration(field)
        when 'vm_native_send' then add_proc_resume_nodes(add_coroutine_route(field),symbol_ids)
        else field
        end
      end
    end

    # GenericGenerator already composes these typed Function and Global IR
    # definitions into continuation_runtime_ir; expose the exact set needed by
    # enumerator callers so integration does not recreate helper source text.
    def continuation_helpers(symbol_ids:)
      ModuleIR::Coroutine.globals + ModuleIR::Coroutine::SIGNATURES.keys.map do |id|
        ModuleIR::Coroutine.new(id,symbols:symbol_ids).function
      end
    end

    def bound_fields(constants:,symbol_ids:,targets:,enum_runtime:,custom_descriptors:)
      enum_targets=NativeValues::ENUM_STEP_METHODS.filter_map do |name|
        target=targets[name];next unless target
        guard(node('i32_and',children:[node('i32_eq',children:[get('method'),i32(NativeValues::ENUM_METHODS.index(name))]),
          node('i32_eq',children:[call('vm_lookup',call('vm_class',get('receiver')),i32(symbol_ids.fetch(name))),i32(target)])]),
          node('return',children:[i32(1)]))
      end
      stop=enum_runtime ? call('vm_collection_enum_stop',get('p'),node('i64_load',[32,8],children:[get('p')]),i32(1)) : call('vm_native_stop')
      enum_names=[]
      enum_names << guard(node('i32_lt_s',children:[get('method'),i32(0)]),node('return',children:[node('i32_sub',children:[i32(0),get('method')])])) if custom_descriptors
      enum_names.concat(NativeValues::ENUM_METHODS.each_with_index.map{|name,index|guard(node('i32_eq',children:[get('method'),i32(index)]),node('return',children:[i32(symbol_ids.fetch(name))]))})
      binding=TEMPLATE.bind(constants:symbol_ids.merge(constants),sequences:{array_enum_targets:enum_targets,enum_stop:[stop],enum_names:enum_names})
      binding.fields.map do |field|
        field.merge('locals'=>binding.local_declarations(field),'body'=>binding.nodes(field.fetch('body')))
      end
    end

    def replace_hash_iteration(field)
      body=field.fetch('body')
      at=body.index{|n|n['op']=='local_set' && n.fetch('arguments',[])==['n'] && n.dig('children',0,'op')=='i32_load' && n.dig('children',0,'arguments')==[32,4]}
      raise ModuleIR::Invalid,'enumerator hash iteration record changed' unless at
      replacement=call('vm_hash_iteration',get('self'),get('sequence'),get('block'),get('parent'),i32(0),i32(0))
      field.merge('body'=>body.take(at)+[replacement])
    end

    def add_coroutine_route(field)
      marker=->(n) { n['op']=='if' && node_equal?(n.fetch('children',[]).first,node('i32_eqz',children:[node('i32_load',[64,4],children:[get('p')])])) }
      route=insert_first_before(field.fetch('body'),marker,node('return',children:[call('vm_coroutine_next',get('p'),get('name'),get('parent'))]))
      raise ModuleIR::Invalid,'native Enumerator route structural site changed' unless route[1]
      field.merge('body'=>route[0])
    end

    def add_proc_resume_nodes(field,symbol_ids)
      body=field.fetch('body')
      yield_marker=->(n) { n['op']=='if' && field_offset_if?(n,40,1) }
      yield_arm=guard(node('i32_eq',children:[node('i32_load',[40,4],children:[get('p')]),i32(2)]),
        node('local_set',['tuple'],children:[call('new_array',get('argc'))]),
        node('memory_copy',children:[call('vm_array_data',get('tuple')),get('argv'),node('i32_mul',children:[get('argc'),i32(8)])]),
        node('return',children:[i32(7),get('tuple'),node('i64_const',[0])]))
      yield_edit=insert_first_before(body,yield_marker,yield_arm)
      raise ModuleIR::Invalid,'native Proc yield structural site changed' unless yield_edit[1]
      body=yield_edit[0]
      metadata=guard(node('i32_eq',children:[node('i32_load',[40,4],children:[get('p')]),i32(2)]),
        guard(node('i32_eq',children:[get('name'),i32(symbol_ids.fetch('arity'))]),node('return',children:[i32(0),node('i64_const',[-7]),node('i64_const',[0])])),
        guard(node('i32_eq',children:[get('name'),i32(symbol_ids.fetch('lambda?'))]),node('return',children:[i32(0),node('i64_const',[2]),node('i64_const',[0])])))
      # The template itself has no generator binding. Symbol IDs are attached
      # by write before calling this helper.
      # Match the exact generic fallback that the legacy String#sub anchored
      # on. Other earlier arity arms (for Method/Proc subclasses) are nested
      # under branches and must remain before the continuation metadata guard.
      metadata_fallback=node('if',children:[node('i32_eq',children:[get('name'),i32(symbol_ids.fetch('arity'))])],
        bodies:[[node('return',children:[i32(0),node('i64_const',[9]),node('i64_const',[0])])]])
      metadata_marker=->(n) { node_equal?(n,metadata_fallback) }
      metadata_edit=insert_first_before(body,metadata_marker,metadata)
      raise ModuleIR::Invalid,'native Proc metadata structural site changed' unless metadata_edit[1]
      body=metadata_edit[0]
      field.merge('body'=>body)
    end

    # Legacy String#sub edits the first textual site. Preserve that ordering
    # while traversing folded nodes in emitted depth-first order.
    def insert_first_before(nodes,predicate,replacement)
      output=[]
      found=false
      nodes.each do |n|
        unless found
          if predicate.call(n)
            output << replacement << n
            found=true
          else
            children,found=insert_first_before(n.fetch('children',[]),predicate,replacement)
            bodies=n.fetch('bodies',[]).map do |body|
              if found
                body
              else
                transformed,found=insert_first_before(body,predicate,replacement)
                transformed
              end
            end
            output << n.merge('children'=>children,'bodies'=>bodies)
          end
        else
          output << n
        end
      end
      [output,found]
    end

    def field_offset_if?(n,offset,value)
      cond=n.fetch('children',[]).first
      node_equal?(cond,node('i32_eq',children:[node('i32_load',[offset,4],children:[get('p')]),i32(value)]))
    end
    def node_equal?(left,right) = left==right
    def guard(condition,*body) = node('if',children:[condition],bodies:[body])
    def node(op,args=[],children:[],bodies:[],results:[]) = {'op'=>op.to_s,'arguments'=>args,'children'=>children,'bodies'=>bodies,'results'=>results}
    def get(name) = node('local_get',[name])
    def i32(value) = node('i32_const',[value])
    def call(name,*children) = node('call',[name],children:children)
  end
end
