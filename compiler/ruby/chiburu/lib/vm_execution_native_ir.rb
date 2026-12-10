# frozen_string_literal: true
require_relative 'native_folded_recipe_ir'
require_relative 'native_static_runtime_ir'
require_relative 'proc_metadata'

module ChiburuPrototype
  module VmExecutionNativeIR
    ROOT = File.join(__dir__, 'native_ir', 'folded')
    TEMPLATE = ModuleIR::NativeFoldedRecipeIR::Template.load(File.join(ROOT, 'generic_runtime_execution.json'))
    ENTRY = NativeStaticRuntimeIR::TEMPLATES.fetch('vm_entry_ext')
    module_function

    def execution_fields(generator)
      fields = []
      entry = ENTRY.document.fetch('fields')
      fields.concat(%w[vm_keyword_slot vm_enter vm_promote_keywords vm_expanded_keyword_send].map do |id|
        entry.find { |field| field['id']==id }
      end)
      fields.unshift({'kind'=>'function','id'=>'vm_error','params'=>[['class','i32']], 'locals'=>[], 'results'=>['i64'], 'exports'=>[],
        'body'=>[call('vm_exception_new',get('class'),const64(0),const32(0),const64(0),const64(0))]})
      fields.concat(TEMPLATE.document.fetch('fields').map { |field| transform_execution(field,generator) })
      fields
    end

    def write_execution_fields(generator, ids=nil)
      fields=execution_fields(generator)
      fields=fields.select { |field| Array(ids).include?(field['id']) } if ids
      ModuleIR::NativeFoldedRecipeIR::Template.new('schema'=>'chiburu.native-folded-ir','version'=>1,
        'fields'=>fields).bind(constants:{type_error_class:generator.type_error_class,
          argument_error_class:generator.argument_error_class}).write_fields
    end

    def write_generated_field(generator, id)
      field = id=='vm_exception_class_name' ? exception_class_name_field(generator) : proc_parameters_field(generator)
      ModuleIR::NativeFoldedRecipeIR::Template.new('schema'=>'chiburu.native-folded-ir','version'=>1,
        'fields'=>[field]).bind.write_fields
    end

    def exception_class_name_field(generator)
      body=generator.instance_variable_get(:@snapshot).fetch('classes').map do |name,data|
        address=generator.blob(name.b)
        test=node('i32_eq',get('class'),const32(data.fetch('id')))
        ret=node('return',call('string_copy',const32(address),const32(name.bytesize)))
        node('if',test,bodies:[[ret]])
      end
      body << call('string_copy',const32(generator.error_pointer),const32(generator.error_length))
      {'kind'=>'function','id'=>'vm_exception_class_name','params'=>[['class','i32']],
        'locals'=>[],'results'=>['i64'],'exports'=>[],'body'=>body}
    end

    def proc_parameters_field(generator)
      return proc_parameters_table_field(generator) if ENV['CHIBURU_REFLECTION_PARAMETER_TABLES']=='1'
      body=[node('local_set',call('new_array',const32(0)),args:['result'])]
      generator.instance_variable_get(:@ireps).each do |record|
        next unless record.fetch('instructions',[]).first&.fetch('op')=='ENTER'
        [0,1].each do |strict|
          rows=ProcMetadata.parameters(record,strict==1)
          row_nodes=rows.flat_map do |row|
            pair=call('new_array',const32(row.length))
            stores=row.each_with_index.filter_map do |part,index|
              symbol=generator.instance_variable_get(:@symbol_ids)[part.to_s]
              next unless symbol
              node('i64_store',call('vm_array_data',get('pair')),
                const64((symbol<<3)|3),args:[index*8,8])
            end
            [node('local_set',pair,args:['pair']),*stores,
             node('drop',call('app_array_push',get('result'),get('pair')))]
          end
          condition=node('i32_and',node('i32_eq',get('id'),const32(record.fetch('id'))),
            node('i32_eq',get('strict'),const32(strict)))
          body << node('if',condition,bodies:[row_nodes+[node('return',get('result'))]])
        end
      end
      body << get('result')
      {'kind'=>'function','id'=>'vm_proc_parameters','params'=>[['id','i32'],['strict','i32']],
        'locals'=>[['result','i64'],['pair','i64']],'results'=>['i64'],'exports'=>[],'body'=>body}
    end

    def proc_parameters_table_field(generator)
      ireps=generator.instance_variable_get(:@ireps)
      symbols=generator.instance_variable_get(:@symbol_ids)
      ids=ireps.map { |record| record.fetch('id') }
      raise Unsupported,'parameter table requires integer nonnegative IREP ids' unless ids.all? { |id| id.is_a?(Integer) && id>=0 }
      raise Unsupported,'parameter table requires unique IREP ids' unless ids.uniq.length==ids.length
      max_id=ids.max || -1
      descriptors=Array.new([max_id+1,0].max*2) { [0,0] }
      shared={}; variants=0; payload_bytes=0
      ireps.each do |record|
        id=record.fetch('id')
        next unless record.fetch('instructions',[]).first&.fetch('op')=='ENTER'
        [0,1].each do |strict|
          variants+=1
          rows=ProcMetadata.parameters(record,strict==1)
          payload=rows.map do |row|
            values=row.map { |part| symbol=symbols[part.to_s]; symbol ? ((symbol<<3)|3) : 0 }
            [row.length].pack('V')+values.pack('Q<*')
          end.join.b
          next if rows.empty?
          pointer=shared[payload]
          unless pointer
            pointer=generator.blob(payload); shared[payload]=pointer; payload_bytes+=payload.bytesize
          end
          descriptors[id*2+strict]=[pointer,rows.length]
        end
      end
      table_pointer=generator.blob(descriptors.flatten.pack('V*'))
      table_size=descriptors.length/2
      if (manifest=generator.instance_variable_get(:@manifest))
        manifest['reflection_parameter_tables']={'enabled'=>true,'descriptor_pointer'=>table_pointer,
          'descriptor_bytes'=>descriptors.length*8,'unique_payload_count'=>shared.length,
          'unique_payload_bytes'=>payload_bytes,'metadata_variants'=>variants,
          'runtime_allocates_fresh_outer_and_row_arrays'=>true,'object_method_parameter_arms_removed'=>true,
          'object_method_arm_removal_reason'=>'vm_object_parameters returns through vm_proc_parameters for every nonnegative IREP id before its embedded native-arm expansion'}
      end
      result_set=node('local_set',call('new_array',const32(0)),args:['result'])
      invalid=node('i32_or',node('i32_gt_u',get('strict'),const32(1)),node('i32_ge_u',get('id'),const32(table_size)))
      early=node('if',invalid,bodies:[[node('return',get('result'))]])
      entry_set=node('local_set',node('i32_add',const32(table_pointer),
        node('i32_mul',node('i32_add',node('i32_mul',get('id'),const32(2)),get('strict')),const32(8))),args:['entry'])
      payload_set=node('local_set',load32(0,get('entry')),args:['payload'])
      rows_set=node('local_set',load32(4,get('entry')),args:['rows'])
      row_set=node('local_set',const32(0),args:['row'])
      slots_set=node('local_set',load32(0,get('payload')),args:['slots'])
      skip_payload=node('local_set',node('i32_add',get('payload'),const32(4)),args:['payload'])
      pair_set=node('local_set',call('new_array',get('slots')),args:['pair'])
      slot_set=node('local_set',const32(0),args:['slot'])
      copy_addr=node('i32_add',call('vm_array_data',get('pair')),node('i32_mul',get('slot'),const32(8)))
      copy_src=node('i32_add',get('payload'),node('i32_mul',get('slot'),const32(8)))
      copy=node('i64_store',copy_addr,node('i64_load',copy_src,args:[0,8]),args:[0,8])
      slot_inc=node('local_set',node('i32_add',get('slot'),const32(1)),args:['slot'])
      slot_loop=node('loop',args:['parameter_slots'],bodies:[[node('if',node('i32_lt_u',get('slot'),get('slots')),
        bodies:[[copy,slot_inc,node('br',args:['parameter_slots'])]])]])
      payload_advance=node('local_set',node('i32_add',get('payload'),node('i32_mul',get('slots'),const32(8))),args:['payload'])
      push=node('drop',call('app_array_push',get('result'),get('pair')))
      row_inc=node('local_set',node('i32_add',get('row'),const32(1)),args:['row'])
      row_loop=node('loop',args:['parameter_rows'],bodies:[[node('if',node('i32_lt_u',get('row'),get('rows')),
        bodies:[[slots_set,skip_payload,pair_set,slot_set,slot_loop,payload_advance,push,row_inc,node('br',args:['parameter_rows'])]])]])
      body=[result_set,early,entry_set,payload_set,rows_set,row_set,row_loop,get('result')]
      {'kind'=>'function','id'=>'vm_proc_parameters','params'=>[['id','i32'],['strict','i32']],
        'locals'=>[['result','i64'],['pair','i64'],['entry','i32'],['payload','i32'],['rows','i32'],['row','i32'],['slots','i32'],['slot','i32']],
        'results'=>['i64'],'exports'=>[],'body'=>body}
    end

    def transform_execution(field,generator)
      deep = Marshal.load(Marshal.dump(field))
      case deep.fetch('id')
      when 'vm_keyword','vm_keywords_left'
        needle=node('i32_add',get('n'),const32(1))
        replacement=call('vm_keyword_slot',load32(28,get('desc')))
        deep['body']=replace_node(deep.fetch('body'),needle,replacement)
        if generator.instance_variable_get(:@native_generic_array) || generator.instance_variable_get(:@app_collection_profile)
          old_data=node('i32_add',get('hash'),node('i32_add',const32(40),node('i32_mul',get('i'),const32(16))))
          new_data=node('i32_add',load32(40,get('hash')),node('i32_add',const32(0),node('i32_mul',get('i'),const32(16))))
          deep['body']=replace_node(deep.fetch('body'),old_data,new_data)
        end
      when 'vm_optional_count'
        needle = node('i32_sub', call('vm_positional_count', get('argc')), get('req'))
        kw = node('i32_and', node('i32_shr_u', load32(28, get('desc')), const32(7)), const32(31))
        deep['body'] = replace_node(deep.fetch('body'), needle, node('i32_sub', needle, kw))
      end
      deep
    end

    def replace_node(nodes, needle, replacement)
      nodes.map do |entry|
        if entry == needle
          Marshal.load(Marshal.dump(replacement))
        else
          entry.merge('arguments'=>entry.fetch('arguments',[]),
            'children'=>replace_node(entry.fetch('children',[]),needle,replacement),
            'bodies'=>entry.fetch('bodies',[]).map { |body| replace_node(body,needle,replacement) })
        end
      end
    end

    def node(op, *children, args: [], bodies: [], results: [])
      {'op'=>op,'arguments'=>args,'children'=>children,'bodies'=>bodies,'results'=>results}
    end
    def get(name) = node('local_get',args:[name])
    def const32(value) = node('i32_const',args:[value])
    def const64(value) = node('i64_const',args:[value])
    def load32(offset, child) = node('i32_load',child,args:[offset,4])
    def call(id,*children) = node('call',*children,args:[id])
  end
end
