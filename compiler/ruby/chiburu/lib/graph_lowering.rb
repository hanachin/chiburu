# frozen_string_literal: true
require_relative 'native_folded_recipe_ir'
module ChiburuPrototype
  class WatGenerator
    # Data-only constants use the same saved Value/Proc facts as GETIV. A
    # proven missing key is lowered to the existing finite Proc call adapter;
    # no independent callback/control engine is introduced.
    def lower_graph_defaults!
      return unless @snapshot['schema_version']==4
      @ireps = Marshal.load(Marshal.dump(@ireps))
      @graph_default_sites=[]
      @graph_values ||= []
      @ireps.each do |record|
        original=record.fetch('instructions')
        expanded=[]; mapping={}; cursor=0; changed=false
        original.each do |ins|
          mapping[ins['pc']]=cursor
          replacement=nil
          if ins['op']=='GETIDX'
            a=ins['args'][0]
            source=graph_local_definition(record,a,ins['pc'])
            key_definition=graph_local_definition(record,a+1,ins['pc'])
            if source && source['op']=='GETIV' && key_definition
              hash_value=@app['ivars'][symbol(record,source['args'][1])]
              hash=hash_value.is_a?(Hash) && @object_by_id[hash_value['ref']]
              key=graph_key_definition(record,key_definition)
              if hash && hash['kind']=='Hash' && key && !hash['entries'].any?{|stored,_|graph_key_equal?(stored,key)}
                # Existing execution permits only writes to proven existing
                # entries, so an absent literal key cannot appear later.
                raise Unsupported,'default_proc lookup under compare_by_identity is not executable' if hash['compare_by_identity']
                graph_shape_stable!(symbol(record,source['args'][1]))
                if hash['default_mode']=='value'
                  value_index=@graph_values.length;@graph_values << hash.fetch('default')
                  replacement=[['LOADGRAPHVALUE',[a,value_index]]]
                  changed=true
                  @graph_default_sites << {'irep'=>record['id'],'source_pc'=>ins['pc'],'hash_id'=>hash['id'],'key'=>key,'proof'=>'fixed-key-absence','mode'=>'value'}
                else
                base=record.fetch('nregs')
                call_index=record['symbols'].index('call') || record['symbols'].length.tap{record['symbols'] << 'call'}
                replacement=[['MOVE',[base+1,a]],['MOVE',[base+2,a+1]],['LOADGRAPHREF',[base,hash['default_proc']['ref']]],['SEND',[base,call_index,2]],['MOVE',[a,base]]]
                record['nregs']=base+3; changed=true
                @graph_default_sites << {'irep'=>record['id'],'source_pc'=>ins['pc'],'hash_id'=>hash['id'],'closure_id'=>hash['default_proc']['ref'],'key'=>key,'proof'=>'fixed-key-absence','mode'=>'proc'}
                end
              end
            end
          end
          if replacement
            replacement.each{|op,args|expanded << {'op'=>op,'args'=>args,'pc'=>cursor};cursor+=1}
          else
            copied=Marshal.load(Marshal.dump(ins));copied['pc']=cursor; expanded << copied;cursor+=1
          end
        end
        next unless changed
        mapping[record['ilen']]=cursor
        original.each_with_index do |ins,index|
          next unless %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(ins['op'])
          next_pc=original[index+1]&.fetch('pc')||record['ilen'];target=jump_target(ins,next_pc)
          copied=expanded.find{|item|item['pc']==mapping.fetch(ins['pc'])}
          displacement=mapping.fetch(target)-(copied['pc']+1)
          raise Unsupported,'graph lowering branch exceeds signed16' unless (-32768...32768).cover?(displacement)
          copied['args'][%w[JMP JMPUW].include?(ins['op']) ? 0 : 1]=displacement & 65535
        end
        record.fetch('catch_handlers',[]).each do |handler|
          %w[begin end target].each{|field|handler[field]=mapping.fetch(handler[field])}
        end
        record['instructions']=expanded;record['ilen']=cursor
      end
    end

    def graph_hash_set_wat
      @graph_hash_set_recipe ||= ModuleIR::NativeFoldedRecipeIR::Template.load(
        File.join(__dir__,'graph_hash_set.folded-ir.json')
      )
      @graph_hash_set_recipe.bind.write_fields
    end

    def graph_shape_stable!(ivar)
      roots=@methods.reject{|name,_|name.end_with?('#initialize')}.values + @objects.select{|o|o['kind']=='Closure'}.map{|o|o['irep']}
      pending=roots.dup; seen={}
      until pending.empty?
        id=pending.shift;next if seen[id];seen[id]=true
        record=@ireps.fetch(id); pending.concat(record.fetch('children'))
        if record['instructions'].any?{|ins|ins['op']=='SETIV' && symbol(record,ins['args'][1])==ivar}
          raise Unsupported,"Hash #{ivar} default lookup lacks current receiver/shape proof after request ivar writes"
        end
      end
    end

    def graph_key_selector(value)
      return ['Symbol',value['symbol']] if value.is_a?(Hash) && value.key?('symbol')
      return ['Nil'] if value.nil?
      return ['Boolean',value] if value==true || value==false
      return ['Integer',value] if value.is_a?(Integer)
      object=value.is_a?(Hash) && @object_by_id[value['ref']]
      return [object.fetch('bytes')].pack('H*') if object && object['kind']=='String' && object['encoding']=='binary'
      if object && %w[Instance Closure].include?(object['kind'])
        klass=object['kind']=='Closure' ? 'Proc' : object['class']; seen={}
        while klass
          raise Unsupported,'cyclic key class ancestry' if seen[klass];seen[klass]=true
          raise Unsupported,"Hash key #{klass} has custom hash/eql? semantics" if @snapshot['methods'].key?("#{klass}#hash") || @snapshot['methods'].key?("#{klass}#eql?")
          parent=@snapshot['classes'].fetch(klass)['super']
          klass=@snapshot['classes'].find{|_,c|c['id']==parent}&.first
        end
        return ['Identity',object['id']]
      end
      raise Unsupported,'Hash key equality/hash semantics unavailable'
    end
    def graph_local_definition(record,register,pc)
      insns=instructions(record);leaders=[insns.first.fetch('pc')]
      record.fetch('catch_handlers',[]).each{|handler|leaders << catch_field(handler,'target')}
      insns.each_with_index do |ins,index|
        next unless %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(ins['op'])
        next_pc=insns[index+1]&.fetch('pc') || record.fetch('ilen')
        leaders << jump_target(ins,next_pc);leaders << next_pc if next_pc<record['ilen']
      end
      block=partition_instruction_blocks(record,leaders).find{|start,_,finish|pc>=start && pc<finish}
      return nil unless block
      cursor=pc;seen={}
      loop do
        return nil if seen[[register,cursor]];seen[[register,cursor]]=true
        definition=last_register_def(block[1],register,cursor)
        return nil unless definition
        unless definition['op']=='MOVE'
          pure=%w[NOP DEBUG MOVE LOADSELF LOADNIL LOADTRUE LOADFALSE LOADI__1 LOADI_0 LOADI_1 LOADI_2 LOADI_3 LOADI_4 LOADI_5 LOADI_6 LOADI_7 LOADI8 LOADINEG LOADI16 LOADI32 LOADSYM STRING GETIV INSTANCEGETIV LOADGRAPHREF LOADGRAPHVALUE ARRAY ARRAY2 HASH]
          span=block[1].select{|ins|ins['pc']>=definition['pc'] && ins['pc']<pc}
          return nil unless span.all?{|ins|pure.include?(ins['op'])}
          return definition
        end
        register=definition['args'][1];cursor=definition['pc']
      end
    end

    def graph_request_selector(record,register,pc)
      definition=graph_local_definition(record,register,pc)
      raise Unsupported,'dynamic/joined Hash key has no local literal proof' unless definition
      key=graph_key_definition(record,definition)
      if key
        return [key['bytes']].pack('H*') if key.key?('bytes')
        return graph_key_selector(key['scalar']) if key.key?('scalar')
        return graph_key_selector(key)
      end
      if definition['op']=='GETIV'
        ivar=symbol(record,definition['args'][1]);graph_shape_stable!(ivar)
        return graph_key_selector(@app.fetch('ivars').fetch(ivar))
      end
      raise Unsupported,'dynamic Hash key has no current literal proof'
    end
    def graph_hash_contract(kind,key_type)
      contract=Components.resolve_core_opcode(kind,'GETIDX').dup
      contract.merge(id: "core.hash.index.graph.#{key_type}.v1",args:[key_type.to_s],
        preconditions:['saved Hash fixed existing key','sealed key hash/eql? semantics','ordered typed lookup'],
        memory:'object-graph-v1',dependencies:['hash.typed_comparison','value.tags'])
    end

    def graph_symbol_id(name)
      entry=@snapshot.fetch('symbols').find{|s|s['name']==name}
      raise Unsupported,"Symbol #{name.inspect} has no intern proof" unless entry
      entry.fetch('id')
    end

    def graph_key_definition(record,ins)
      case ins['op']
      when 'STRING' then {'bytes'=>pool(record,ins['args'][1]),'encoding'=>'binary'}
      when 'LOADSYM'
        name=symbol(record,ins['args'][1]); entry=@snapshot.fetch('symbols').find{|s|s['name']==name}
        entry && {'symbol'=>entry['id']}
      when /\ALOADI_([0-7])\z/ then {'scalar'=>Regexp.last_match(1).to_i}
      when 'LOADI8' then {'scalar'=>ins['args'][1]}
      when 'LOADNIL' then {'scalar'=>nil}
      when 'LOADTRUE' then {'scalar'=>true}
      when 'LOADFALSE' then {'scalar'=>false}
      end
    end
    def graph_key_equal?(stored,key)
      return stored==key if key.key?('symbol')
      return stored==key['scalar'] if key.key?('scalar')
      object=stored.is_a?(Hash) && @object_by_id[stored['ref']]
      object && object['kind']=='String' && object['bytes']==key['bytes'] && object['encoding']==key['encoding']
    end
  end
end
