# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    alias_method :array_lowering_before_hash_default_calls, :lower_array_opcodes!
    def lower_array_opcodes!
      array_lowering_before_hash_default_calls
      return unless @snapshot['schema_version']==4
      @ireps.each do |record|
        list=instructions(record);calls={}
        list.each do |ins|
          name=ins['op']=='GETIDX' ? '[]' : (ins['op']=='SEND' && ins['args'][2]==1 ? symbol(record,ins['args'][1]) : nil)
          next unless %w[default []].include?(name)
          next if @snapshot['methods'].key?("Hash##{name}")
          raise Unsupported,'Hash#[] default callback requires native Hash#key?' if name=='[]' && @snapshot['methods'].key?('Hash#key?')
          source=app_reference_definition(record,ins['args'][0],ins['pc']);next unless source && source['op']=='GETIV'
          value=@app.fetch('ivars',{})[symbol(record,source['args'][1])];object=value.is_a?(Hash) && @object_by_id[value['ref']]
          next unless object && object['kind']=='Hash' && object['default_proc']
          changed=@ireps.any?{|r|(r['symbols'] & %w[default= default_proc= replace]).any?}
          raise Unsupported,'Hash#default callback: mutable default Proc identity requires current state dispatch' if changed
          calls[ins['pc']]={'closure'=>object['default_proc']['ref'],'lookup'=>name=='[]'}
        end
        next if calls.empty?
        mapping=list.each_with_index.to_h{|ins,index|[ins['pc'],index*16]};mapping[record['ilen']]=list.length*16
        base=record['nregs'];record['nregs']+=3
        call_symbol=record['symbols'].index('call') || record['symbols'].length.tap{record['symbols']<<'call'}
        key_symbol=record['symbols'].index('key?') || record['symbols'].length.tap{record['symbols']<<'key?'}
        expanded=[]
        list.each_with_index do |ins,index|
          pc=mapping.fetch(ins['pc']);a=ins['args'][0]
          if (site=calls[ins['pc']])
            closure=site['closure']
            sequence=[['MOVE',[base+1,a]],['MOVE',[base+2,a+1]],['LOADGRAPHREF',[base,closure]],['SEND',[base,call_symbol,2]],['MOVE',[a,base]]]
            if site['lookup']
              sequence=[['MOVE',[base,a]],['MOVE',[base+1,a+1]],['SEND',[base,key_symbol,1]],['JMPIF',[base,0]]]+sequence+[['JMP',[0]]]
            end
            sequence.each_with_index do |(op,args),offset|
              item={'pc'=>pc+offset,'op'=>op,'args'=>args,'hash_default_callback_source'=>ins['pc']}
              item['aot_jump_target']=pc+10 if op=='JMPIF'
              item['aot_jump_target']=pc+16 if op=='JMP'
              expanded<<item
            end
            if site['lookup']
              copy=Marshal.load(Marshal.dump(ins));copy['pc']=pc+10
              copy['hash_default_present_branch']=true
              expanded<<copy
            end
          else
            copy=Marshal.load(Marshal.dump(ins));copy['pc']=pc
            copy['aot_jump_target']=mapping.fetch(jump_target(ins,list[index+1]&.fetch('pc') || record['ilen'])) if %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(ins['op'])
            expanded<<copy
          end
        end
        record['instructions']=expanded;record['catch_handlers'].each{|h|%w[begin end target].each{|key|h[key]=mapping.fetch(h[key])}}
        record['ilen']=mapping.fetch(record['ilen'])
      end
      @app_reference_reaching_cache={}
    end
  end
end
