# frozen_string_literal: true
require_relative 'native_folded_recipe_ir'
require_relative 'core_operations_runtime'
module ChiburuPrototype
  module CoreRuntimeIR
    TEMPLATE=ModuleIR::NativeFoldedRecipeIR::Template.load(File.join(__dir__,'native_ir/folded/core_operations_runtime.json'))
    module_function
    def node(op,*children,args:[],bodies:[])
      {'op'=>op.to_s,'arguments'=>args,'children'=>children,'bodies'=>bodies,'results'=>[]}
    end
    def get(name) = node(:local_get,args:[name.to_s])
    def c(value) = node(:i32_const,args:[value])
    def z = node(:i64_const,args:[0])
    def call(name,*args) = node(:call,*args,args:[name])
    def ret(*args) = node(:return,*args)
    def guard(condition,*body) = node(:if,condition,bodies:[body])
    def error(klass) = ret(c(1),call('vm_error',c(klass)),z)
    def arity(count,klass) = guard(node(:i32_ne,get(:argc),c(count)),error(klass))
    def field(id,params,body)
      {'kind'=>'function','id'=>id,'params'=>params,'locals'=>[],'results'=>%w[i32 i64 i64],'exports'=>[],'body'=>body}
    end
    def write(fields,constants:{},sequences:{})
      ModuleIR::NativeFoldedRecipeIR::Template.new('schema'=>'chiburu.native-folded-ir','version'=>1,'fields'=>fields).bind(constants:constants,sequences:sequences).write_fields
    end
  end
  # Reopen the existing runtime mixin from a separately pinned typed producer.
  # The archived emitter is retained verbatim as the equivalence oracle.
  module CoreOperationsRuntime
    def generic_value_runtime_wat
      ir=CoreRuntimeIR
      used=@active_ireps.flat_map{|r|r['instructions'].filter_map{|i|i['core_operation']}}.uniq
      fixed_targets=@active_ireps.flat_map{|r|r['instructions'].filter_map{|i|i['core_fixed']}}.uniq
      arms=used.map do |operation|
        kind,selector,argc=CoreOperations::CATALOG.fetch(operation)
        id=CoreOperations::CATALOG.keys.index(operation)
        body=[]
        if operation=='__core_mutex_validate_yield' || operation=='__core_regexp_options'
          expected=operation=='__core_mutex_validate_yield' ? NativeValues::MUTEX_KIND : 1
          body << ir.guard(ir.node(:i32_ne,ir.call('vm_kind',ir.get(:self)),ir.c(expected)),ir.error(type_error_class))
          body << ir.arity(0,argument_error_class)
          body << ir.ret(ir.call(operation=='__core_mutex_validate_yield' ? 'vm_native_mutex_validate_yield' : 'vm_regexp_options',ir.get(operation=='__core_mutex_validate_yield' ? :parent : :self)))
        elsif operation=='__core_string_split_regexp'
          body << ir.arity(2,argument_error_class)
          body << ir.ret(ir.call('vm_native_string_split_regexp',ir.get(:self),ir.get(:argv),ir.get(:parent)))
        else
          if kind!='Object'
            expected={'String'=>1,'Array'=>2,'Hash'=>3,'Range'=>13,'Mutex'=>NativeValues::MUTEX_KIND}.fetch(kind)
            body << ir.guard(ir.node(:i32_ne,ir.call('vm_kind',ir.get(:self)),ir.c(expected)),ir.error(type_error_class))
          end
          if kind=='Array' && %w[[] []=].include?(selector)
            first=ir.node(:i64_load,ir.get(:argv),args:[0,8])
            body << ir.guard(ir.node(:i64_ne,ir.node(:i64_and,first,ir.node(:i64_const,args:[7])),ir.node(:i64_const,args:[1])),ir.error(type_error_class))
          end
          body << ir.arity(argc,argument_error_class)
          body << ir.node(:global_set,ir.c(1),args:['vm_object_native_only'])
          body << ir.node(:global_set,ir.c(1),args:['vm_object_allow_private'])
          body << ir.ret(ir.call('vm_send',ir.get(:self),ir.c(@symbol_ids.fetch(selector)),ir.get(:argv),ir.get(:argc),ir.get(:parent),ir.z))
        end
        ir.guard(ir.node(:i32_eq,ir.get(:op),ir.c(id)),*body)
      end
      fixed=fixed_targets.map do |target|
        owner=cid(target['owner'])
        check=ir.guard(ir.node(:i32_eqz,ir.call('vm_class_descendant',ir.call('vm_object_dispatch_class',ir.get(:self)),ir.c(owner))),ir.error(type_error_class))
        invoke=ir.ret(ir.call('vm_object_exec_method',ir.get(:id),ir.get(:self),ir.get(:args),ir.get(:argc),ir.get(:block),ir.c(owner),ir.c(@symbol_ids.fetch(target['name'])),ir.z))
        ir.guard(ir.node(:i32_eq,ir.get(:id),ir.c(target['id'])),check,invoke)
      end
      fixed_field=ir.field('core_fixed_send',[['id','i32'],['self','i64'],['args','i32'],['argc','i32'],['block','i64']],fixed+[ir.node(:unreachable)])
      errors=(0..255).filter_map do |byte|
        next if [105,109,120].include?(byte)
        char=byte<128 ? byte.chr : "\\x%02X"%byte
        message="unknown regexp option: #{char}".b; at=blob(message)
        error=ir.ret(ir.c(1),ir.call('vm_exception_new',ir.c(cid('ArgumentError')),ir.call('string_copy',ir.c(at),ir.c(message.bytesize)),ir.c(1),ir.z,ir.z),ir.z)
        ir.guard(ir.node(:i32_eq,ir.get(:byte),ir.c(byte)),error)
      end
      regexp=ir.write(ir::TEMPLATE.document['fields'].select{|f|f['id']=='vm_regexp_options'},sequences:{regexp_option_errors:errors})
      split=used.include?('__core_string_split_regexp') ? string_split_regexp_runtime_wat : ''
      internal=ir.field('core_internal_send',[['op','i32'],['self','i64'],['argv','i32'],['argc','i32'],['parent','i32']],arms+[ir.node(:unreachable)])
      super+"\n"+ir.write([fixed_field])+"\n"+regexp+"\n"+split+"\n"+ir.write([internal])
    end
    def string_split_regexp_runtime_wat
      classes=@snapshot.fetch('classes',{})
      match_data=classes['MatchData'];object=classes['Object']
      match_data_id=match_data && match_data['id']
      unique_match_data=match_data_id.is_a?(Integer) && match_data_id>0 && match_data_id<=0xffffffff && classes.values.count{|entry|entry['id']==match_data_id}==1
      valid_object=object && object['id'].is_a?(Integer) && object['id']>0 && object['id']<=0xffffffff && !object['module'] && classes.values.count{|entry|entry['id']==object['id']}==1
      unless unique_match_data && valid_object && !match_data['module'] && match_data['super']==object['id'] && %w[@regexp @string @spans].all?{|name|@ivars.include?(name) && @symbol_ids[name]}
        raise Unsupported,'native Regexp split requires exact MatchData class layout and @regexp/@string/@spans slots'
      end
      url='regexp://split/data';url_at=blob(url.b);url_bytes=url.bytesize
      receiver_message='String#split regexp receiver is not String'.b;receiver_at=blob(receiver_message)
      limit_message='String#split regexp limit is not Integer'.b;limit_at=blob(limit_message)
      separator_message='String#split regexp separator is not Regexp'.b;separator_at=blob(separator_message)
      separator_class_message='String#split regexp separator has unexpected class'.b;separator_class_at=blob(separator_class_message)
      source_message='String#split regexp source is not String'.b;source_at=blob(source_message)
      options_message='String#split regexp options are not Integer'.b;options_at=blob(options_message)
      result_message='regexp://split/data returned an invalid split state'.b;result_at=blob(result_message)
      limit_prefix='integer '.b;limit_prefix_at=blob(limit_prefix)
      limit_big_suffix=" too big to convert to 'int'".b;limit_big_suffix_at=blob(limit_big_suffix)
      limit_small_suffix=" too small to convert to 'int'".b;limit_small_suffix_at=blob(limit_small_suffix)
      CoreRuntimeIR.write(CoreRuntimeIR::TEMPLATE.document['fields'].reject{|f|f['id']=='vm_regexp_options'},constants:{
          'constant_0'=>limit_prefix_at,
          'constant_1'=>limit_prefix.bytesize,
          'constant_2'=>limit_big_suffix_at,
          'constant_3'=>limit_big_suffix.bytesize,
          'constant_4'=>limit_small_suffix_at,
          'constant_5'=>limit_small_suffix.bytesize,
          'constant_6'=>cid('RangeError'),
          'constant_7'=>cid('RuntimeError'),
          'constant_8'=>result_at,
          'constant_9'=>result_message.bytesize,
          'constant_10'=>cid('TypeError'),
          'constant_11'=>receiver_at,
          'constant_12'=>receiver_message.bytesize,
          'constant_13'=>cid('TypeError'),
          'constant_14'=>limit_at,
          'constant_15'=>limit_message.bytesize,
          'constant_16'=>cid('TypeError'),
          'constant_17'=>separator_at,
          'constant_18'=>separator_message.bytesize,
          'constant_19'=>cid('Regexp'),
          'constant_20'=>cid('TypeError'),
          'constant_21'=>separator_class_at,
          'constant_22'=>separator_class_message.bytesize,
          'constant_23'=>@symbol_ids.fetch('@source'),
          'constant_24'=>cid('TypeError'),
          'constant_25'=>source_at,
          'constant_26'=>source_message.bytesize,
          'constant_27'=>@symbol_ids.fetch('@options'),
          'constant_28'=>cid('TypeError'),
          'constant_29'=>options_at,
          'constant_30'=>options_message.bytesize,
          'constant_31'=>url_at,
          'constant_32'=>url_bytes,
          'constant_33'=>match_data_id,
          'constant_34'=>@symbol_ids.fetch('@regexp'),
          'constant_35'=>@symbol_ids.fetch('@string'),
          'constant_36'=>@symbol_ids.fetch('@spans')
      })
    end
  end
end
