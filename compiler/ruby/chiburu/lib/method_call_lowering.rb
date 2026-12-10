# frozen_string_literal: true
require_relative 'super_call_lowering'
module ChiburuPrototype
  class MethodCallLowering
    def self.apply(snapshot, structural_receivers: false)
      snapshot=SuperCallLowering.apply(snapshot)
      methods=snapshot['objects']&.any?{|object|object['method_value']}
      brackets=(snapshot['objects']&.any?{|object|object['kind']=='Closure'} || snapshot['ireps'].any?{|record|record['instructions'].any?{|ins|%w[BLOCK LAMBDA].include?(ins['op'])}}) && snapshot['ireps'].any?{|record|record['instructions'].any?{|ins|(%w[GETIDX GETIDX0].include?(ins['op']) || (%w[SEND SEND0 SENDB].include?(ins['op']) && record['symbols'][ins['args'][1]]=='[]'))}}
      return snapshot unless methods || brackets
      copy=Marshal.load(Marshal.dump(snapshot))
      generator=WatGenerator.allocate
      generator.instance_variable_set(:@snapshot,copy)
      generator.instance_variable_set(:@ireps,copy.fetch('ireps'))
      generator.instance_variable_set(:@objects,copy.fetch('objects'))
      generator.instance_variable_set(:@object_by_id,copy.fetch('objects').to_h{|object|[object.fetch('id'),object]})
      generator.instance_variable_set(:@app,copy.fetch('objects').find{|object|object['id']==copy.fetch('root_app_id')})
      generator.instance_variable_set(:@methods,copy.fetch('methods'))
      if methods
        copy.fetch('objects').select{|object|object['method_value']}.each do |object|
          value=object['method_value'];kind=value['bound'] ? 'Method' : 'UnboundMethod'
          raise Unsupported,'saved Method descriptor contract is invalid' unless object['kind']=='Instance' && object['class']==kind && copy['classes'].dig(kind,'builtin') && copy['classes'].key?(value['owner']) && value['irep'].is_a?(Integer) && value['irep']>=0 && copy['ireps'][value['irep']] && [true,false].include?(value['bound'])
          raise Unsupported,'captured Method definition requires interpreter dispatch' if value['body'] || copy.fetch('core_methods',{}).merge(copy.fetch('methods',{}))[value['owner']+'#'+value['selector']]!=value['irep']
          %w[call bind bind_call].each{|name|raise Unsupported,'saved Method API requires sealed lookup' if generator.closed_instance_method_lookup(kind,name)}
        end
      end
      generator.lower_proc_bracket_calls! if brackets
      generator.specialize_saved_method_closure_codes! if methods
      normalized=methods ? generator.lower_saved_method_values! : copy
      if methods
        # Validate the closed receiver proof even when VM execution is selected.
        if structural_receivers
          generator.validate_structural_saved_method_receivers!
        else
          WatGenerator.new(Marshal.load(Marshal.dump(normalized)))
        end
      end
      normalized
    end
  end
  class WatGenerator
    def specialize_saved_method_closure_codes!
      groups=@objects.select{|object|object['kind']=='Closure'}.group_by{|object|object['irep']}
      total=0
      groups.each do |id,closures|
        next unless closures.length>1
        record=@ireps.fetch(id)
        captured=closures.any? do |closure|
          instructions(record).any? do |ins|
            next false unless ins['op']=='GETUPVAR'
            env=@object_by_id.fetch(closure.fetch('env').fetch('ref'))
            ins['args'][2].times{env=@object_by_id.fetch(env.fetch('parent').fetch('ref'))}
            cell=env.fetch('cells').find{|slot,_|slot==ins['args'][1]}
            value=cell && @object_by_id.fetch(cell.last.fetch('ref'))['value']
            value.is_a?(Hash) && @object_by_id[value['ref']]&.key?('method_value')
          end
        end
        next unless captured
        parent=@ireps.find{|candidate|candidate['children'].include?(id)}
        raise Unsupported,'saved Method wrapper has no lexical code owner' unless parent
        closures.each do |closure|
          raise Unsupported,'saved Method wrapper specialization exceeds closed context budget' if (total+=1)>256
          clone,_index=proc_api_clone_body(parent,record)
          clone['saved_method_wrapper_source']=id
          closure['irep']=clone['id']
        end
      end
    end

    def structural_saved_method_receiver(record,register,pc)
      definition=proc_api_unique_definition(record,register,pc)
      return nil unless definition
      case definition['op']
      when 'LOADSELF'
        @app if proc_api_root_record?(record)
      when 'GETIV'
        return nil unless proc_api_root_record?(record)
        field=symbol(record,definition['args'][1])
        return nil if @ireps.any?{|r|r['id']!=@methods['App#initialize'] && instructions(r).any?{|ins|ins['op']=='SETIV' && symbol(r,ins['args'][1])==field}}
        value=@app.fetch('ivars')[field];value.is_a?(Hash) && @object_by_id[value['ref']]
      when 'SEND0'
        if symbol(record,definition['args'][1])=='__chiburu_bound_receiver'
          method=saved_method_descriptor(record,register,definition['pc'])
          value=method && method.dig('ivars','@receiver');value.is_a?(Hash) && @object_by_id[value['ref']]
        end
      end
    end
    def validate_structural_saved_method_receivers!
      @ireps.each do |record|
        instructions(record).each do |ins|
          saved=ins['saved_method_bind'] || ins['saved_method_call'];next unless saved
          register=ins['saved_method_bind'] ? ins['args'][1] : ins['args'][0]
          object=structural_saved_method_receiver(record,register,ins['pc'])
          raise Unsupported,'VM saved Method requires a structural owner proof; use full AOT for propagated receivers' unless object && saved_method_owner_candidates?([object],saved['owner'])
        end
      end
    end

    def saved_method_descriptor(record,register,pc)
      definition=proc_api_unique_definition(record,register,pc);return nil unless definition
      value=case definition['op']
      when 'GETIV'
        return nil unless proc_api_root_record?(record)
        field=symbol(record,definition['args'][1])
        roots=@methods.reject{|name,_|name.end_with?('#initialize')}.values+@objects.select{|object|object['kind']=='Closure'}.map{|object|object['irep']}
        queue=roots.dup;visited=Set.new;mutable=false
        until queue.empty?
          id=queue.shift;next unless visited.add?(id);r=@ireps.fetch(id)
          mutable ||= instructions(r).any?{|ins|ins['op']=='SETIV' && symbol(r,ins['args'][1])==field}
          queue.concat(r['children'])
        end
        return nil if mutable
        @app['ivars'][field]
      when 'GETUPVAR'
        closures=@objects.select{|object|object['kind']=='Closure' && object['irep']==record['id']}
        return nil unless closures.one?
        # Nested closures may address this saved cell at a larger lexical depth.
        return nil if @objects.select{|object|object['kind']=='Closure'}.any? do |closure|
          queue=[[closure['irep'],0]];seen=Set.new;written=false
          until queue.empty?
            id,depth=queue.shift;next unless seen.add?([id,depth]);r=@ireps.fetch(id)
            written ||= instructions(r).any?{|ins|ins['op']=='SETUPVAR' && ins['args'][1]==definition['args'][1] && ins['args'][2]>=depth}
            queue.concat(r['children'].map{|child|[child,depth+1]})
          end
          written
        end
        env=@object_by_id.fetch(closures.first['env']['ref']);definition['args'][2].times{env=@object_by_id.fetch(env['parent']['ref'])}
        cell=env['cells'].find{|slot,_|slot==definition['args'][1]};cell && @object_by_id.fetch(cell.last['ref'])['value']
      end
      object=value.is_a?(Hash) && value['ref'] && @object_by_id[value['ref']]
      object if object && object['method_value']
    end
    def saved_method_binding_uses_safe?(record,binder)
      aliases=[binder['args'][0]];ops=instructions(record)
      return false unless ops.drop(ops.index(binder)+1).any?{|ins|%w[SEND SEND0 SENDB].include?(ins['op']) && symbol(record,ins['args'][1])=='call'}
      ops.drop(ops.index(binder)+1).all? do |ins|
        a,b,c=ins['args'];op=ins['op']
        if op=='MOVE'
          source=aliases.include?(b);aliases.delete(a);aliases<<a if source;next true
        end
        if %w[SEND SEND0 SENDB].include?(op) && aliases.include?(a) && symbol(record,b)=='call'
          reads=(a+1..a+(c.to_i&15)+1).to_a;next false unless (aliases & reads).empty?
          aliases.delete(a);next true
        end
        reads=case op
        when /\ALOAD/,'STRING','GETIV','GETCONST','ENTER','NOP','DEBUG','JMP','JMPUW','BLOCK','LAMBDA' then []
        when 'ARRAY' then (a...a+b).to_a
        when 'ARRAY2' then (b...b+c).to_a
        when 'HASH' then (a...a+b*2).to_a
        when 'SEND','SSEND','SENDB','SSENDB' then (a..a+(c.to_i&15)+1).to_a
        when 'ADD','SUB','MUL','DIV','EQ','LT','LE','GT','GE','GETIDX','SETIDX','STRCAT' then [a,a+1,a+2]
        else [a] end
        next false unless (aliases & reads).empty?
        aliases.delete(a) unless %w[SETIV SETUPVAR JMPIF JMPNOT JMPNIL RETURN RETURN_BLK SETIDX].include?(op)
        true
      end
    end
    def saved_method_selector(value)
      name="__chiburu_saved_method_#{value['irep']}";key=value['owner']+'#'+name
      @saved_method_selectors ||= {};@saved_method_original_names ||= {}
      @saved_method_original_names[key]=value['selector']
      raise Unsupported,'saved method internal selector conflicts with Ruby source' if !@saved_method_selectors[key] && (@methods.key?(key) || @ireps.any?{|r|r['symbols'].include?(name)})
      unless @methods.key?(key)
        clone,_index=proc_api_clone_body(@ireps.first,@ireps.fetch(value['irep']))
        @methods[key]=clone['id'];@saved_method_selectors[key]=true
        copy_saved_method_lexical_metadata(value['irep'],clone['id'])
      end
      name
    end
    # proc_api_clone_body duplicates code and child IREPs, but the lexical
    # owner/nesting tables live beside the IREP array in the snapshot. Preserve
    # those source mappings by position; never infer them from the bind
    # receiver or the call-site lexical context.
    def copy_saved_method_lexical_metadata(source_id,target_id)
      owners=@snapshot.fetch('irep_owners',{})
      nestings=@snapshot.fetch('irep_nesting',{})
      source=@ireps.fetch(source_id);target=@ireps.fetch(target_id)
      if (owner=owners[source_id.to_s] || owners[source_id])
        (owners[target_id.to_s]=owner) if @snapshot.key?('irep_owners')
      end
      if (nesting=nestings[source_id.to_s] || nestings[source_id])
        (nestings[target_id.to_s]=Marshal.load(Marshal.dump(nesting))) if @snapshot.key?('irep_nesting')
      end
      source.fetch('children',[]).zip(target.fetch('children',[])).each do |source_child,target_child|
        copy_saved_method_lexical_metadata(source_child,target_child)
      end
    end
    def saved_bound_receiver_selector
      name='__chiburu_bound_receiver';key='Method#'+name
      unless @methods.key?(key)
        raise Unsupported,'bound receiver internal selector conflicts with Ruby source' if @ireps.any?{|r|r['symbols'].include?(name)}
        body=[{'op'=>'ENTER','args'=>[0]},{'op'=>'GETIV','args'=>[1,0]},{'op'=>'RETURN','args'=>[1]}]
        child,_index=proc_api_child(@ireps.first,body,0,nregs:2,nlocals:2)
        child['symbols']=['@receiver'];@methods[key]=child['id']
      end
      name
    end
    def lower_saved_method_values!
      @ireps.each do |record|
        replacements={};bindings={};hidden=record['nregs']
        instructions(record).each do |ins|
          next unless %w[SEND SEND0 SENDB].include?(ins['op'])
          a,b,c=ins['args'];name=symbol(record,b)
          if name=='bind' && c==1 && (descriptor=saved_method_descriptor(record,a,ins['pc'])) && !descriptor['method_value']['bound']
            raise Unsupported,'bound Method escapes its proved call sites' unless saved_method_binding_uses_safe?(record,ins)
            bindings[ins['pc']]={descriptor:descriptor,receiver:hidden};hidden+=1
            replacements[ins['pc']]=[{'op'=>'MOVE','args'=>[hidden-1,a+1],'saved_method_bind'=>descriptor['method_value']},{'op'=>'LOADNIL','args'=>[a]}]
          elsif name=='call'
            binder=proc_api_unique_definition(record,a,ins['pc']);entry=binder && bindings[binder['pc']]
            descriptor=entry ? entry[:descriptor] : saved_method_descriptor(record,a,ins['pc'])
            raise Unsupported,'UnboundMethod#call is not a supported Method invocation' if descriptor && !entry && !descriptor['method_value']['bound']
            next unless descriptor && (entry || descriptor['method_value']['bound'])
            if entry
              receiver={'op'=>'MOVE','args'=>[a,entry[:receiver]]}
            else
              selector=saved_bound_receiver_selector
              index=record['symbols'].index(selector) || record['symbols'].length.tap{record['symbols'] << selector}
              receiver={'op'=>'SEND0','args'=>[a,index]}
            end
            selector=saved_method_selector(descriptor['method_value']);index=record['symbols'].index(selector) || record['symbols'].length.tap{record['symbols'] << selector}
            call=Marshal.load(Marshal.dump(ins));call['args'][1]=index;call['saved_method_call']=descriptor['method_value']
            replacements[ins['pc']]=[receiver,call]
          elsif name=='bind_call' && (descriptor=saved_method_descriptor(record,a,ins['pc'])) && !descriptor['method_value']['bound']
            info=AppKeywordEntry.decode_call(c || 0);count=info[:positional_count]
            raise Unsupported,'saved bind_call packed receiver requires an argument-array adapter' unless (1..14).cover?(count)
            selector=saved_method_selector(descriptor['method_value']);index=record['symbols'].index(selector) || record['symbols'].length.tap{record['symbols'] << selector}
            seq=[{'op'=>'MOVE','args'=>[a,a+1]}]
            tail=count-1+(info[:keyword_count]==15 ? 1 : info[:keyword_count]*2)+(ins['op']=='SENDB' ? 1 : 0)
            tail.times{|n|seq << {'op'=>'MOVE','args'=>[a+1+n,a+2+n]}}
            call=Marshal.load(Marshal.dump(ins));call['args']=[a,index,(c&240)+(count-1)];call['saved_method_call']=descriptor['method_value'];seq<<call
            replacements[ins['pc']]=seq
          elsif saved_method_descriptor(record,a,ins['pc']) && %w[bind bind_call to_proc arity parameters source_location unbind owner name super_method receiver].include?(name)
            raise Unsupported,"saved Method##{name} requires an explicit API/argument contract"
          end
        end
        next if replacements.empty?
        record['nregs']=hidden;proc_api_rewrite(record,replacements)
        instructions(record).each_with_index do |op,index|
          next unless %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(op['op']) && op.key?('aot_jump_target')
          operand=%w[JMP JMPUW].include?(op['op']) ? 0 : 1
          op['args'][operand]=(op['aot_jump_target']-(index+1)) & 65535
        end
      end
      @snapshot.merge('ireps'=>@ireps,'methods'=>@methods,'aot_lookup_methods'=>@snapshot.fetch('aot_lookup_methods',{}).merge(@methods),'saved_method_original_names'=>@saved_method_original_names || {},'saved_method_lowering'=>true)
    end
  end
end
