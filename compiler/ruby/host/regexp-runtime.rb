# frozen_string_literal: true
# Separate typed-IR producer for the WIT experiment. No WAT rewriting.
module ChiburuWIT
  module RegexpRuntime
    def all_saved_regexp_literal_handler(row)
      record=@ireps.find{|item|item['id']==row.fetch('irep')}
      ins=record&.fetch('instructions')&.find{|item|item['pc']==row.fetch('pc')}
      raise Unsupported,'all_saved regexp literal site does not match an instruction' unless ins
      a,selector_index,c=ins.fetch('args');selector=record.fetch('symbols').fetch(selector_index)
      token=row.fetch('token');options=row.fetch('options')
      raise Unsupported,'all_saved regexp literal has invalid token/options' unless token.match?(/\A[0-9a-f]{16}\z/) && options.is_a?(Integer) && options>=0 && options<=255
      raise Unsupported,'all_saved regexp literal instruction mismatch' unless ins['op']=='SSEND' && selector==row.fetch('synthetic_name') && c==3
      instruction_index=record.fetch('instructions').index(ins)
      bindings={a:a,options:options,token:source_site_string(token),host_regexp:cid('Host::Regexp'),metadata_symbol:@symbol_ids.fetch('metadata')}
      bindings[:failure]=source_site_string('NotImplementedError: source-lowered regexp literal arguments mismatch')
      bindings[:exception_class]=cid('NotImplementedError')
      bindings[:regexp_class]=cid('Regexp')
      bindings[:source_symbol]=@symbol_ids.fetch('@source');bindings[:options_symbol]=@symbol_ids.fetch('@options')
      emit_source_site(:regexp_literal,row,instruction_index,bindings)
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
      receiver_message='String#split regexp receiver is not String'.b;receiver_at=blob(receiver_message)
      limit_message='String#split regexp limit is not Integer'.b;limit_at=blob(limit_message)
      separator_message='String#split regexp separator is not Regexp'.b;separator_at=blob(separator_message)
      separator_class_message='String#split regexp separator has unexpected class'.b;separator_class_at=blob(separator_class_message)
      source_message='String#split regexp source is not String'.b;source_at=blob(source_message)
      options_message='String#split regexp options are not Integer'.b;options_at=blob(options_message)
      result_message='Host::Regexp.split_state returned an invalid split state'.b;result_at=blob(result_message)
      limit_prefix='integer '.b;limit_prefix_at=blob(limit_prefix)
      limit_big_suffix=" too big to convert to 'int'".b;limit_big_suffix_at=blob(limit_big_suffix)
      limit_small_suffix=" too small to convert to 'int'".b;limit_small_suffix_at=blob(limit_small_suffix)
      ir=ChiburuPrototype::CoreRuntimeIR
      fields=Marshal.load(Marshal.dump(ir::TEMPLATE.document['fields'].reject{|f|f['id']=='vm_regexp_options'}))
      split=fields.find{|f|f['id']=='vm_native_string_split_regexp'}
      raise 'Regexp split recipe changed' unless split['body'][36]['arguments']==['host_read'] && split['body'][32]['arguments']==['frame']
      unless cid('Host::Regexp')>0 && @symbol_ids.key?('__wit_split')
        return ir.write([ir.field('vm_native_string_split_regexp',[['self','i64'],['argv','i32'],['parent','i32']],[ir.error(cid('NotImplementedError'))])])
      end
      split['body'][32..36]=[ir.call('wit_regexp_split_tuple_guest',ir.call('vm_array_data',ir.get('payload')))]
      ir.write(fields,constants:{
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
          'constant_33'=>match_data_id,
          'constant_34'=>@symbol_ids.fetch('@regexp'),
          'constant_35'=>@symbol_ids.fetch('@string'),
          'constant_36'=>@symbol_ids.fetch('@spans')
      })
    end
  end
end
module ChiburuWIT
  module RegexpLiteralSite
      def regexp_literal
        return super unless @bindings.key?(:host_regexp) || @bindings.key?('host_regexp')
        pattern=load(args_base);flags=argument(1);token=argument(2)
        bad=failure(:failure)+[branch(:event)]
        invalid=[op(:i32_ne,call('vm_kind',pattern),i32(1)),op(:i64_ne,flags,i64(bind(:options)*8+1)),
          op(:i32_ne,call('vm_kind',token),i32(1)),op(:i64_ne,call('vm_string_compare',token,string(:token)),i64(1))]
        invalid.map { |test| cond(test,bad) }+[
          set(:value,call('vm_string_char_slice',pattern,i64(1),call('vm_string_char_length',pattern))),freeze_string(get(:value)),
          set(:scratch,pointer(call('new_array',i32(2)))),store(array(op(:i64_extend_i32_u,get(:scratch))),get(:value)),
          store(array(op(:i64_extend_i32_u,get(:scratch))),flags,8),
          call('wit_regexp_metadata_guest',array(op(:i64_extend_i32_u,get(:scratch)))),*tuple,event,
          set(:value,call('vm_instance',i32(bind(:regexp_class)))),store(address,get(:value)),
          call('vm_object_ivar',get(:value),i32(bind(:source_symbol)),load(array(op(:i64_extend_i32_u,get(:scratch)))),i32(1)),*tuple,event,
          call('vm_object_ivar',load(address),i32(bind(:options_symbol)),flags,i32(1)),*tuple,event,freeze_string(load(address)),branch(:run)]
      end
  end
end
ChiburuPrototype::ModuleIR::SourceSite.prepend(ChiburuWIT::RegexpLiteralSite)
