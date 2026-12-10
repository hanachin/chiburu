# frozen_string_literal: true
module ChiburuPrototype
  # AOT-only decoded catalog. Never pass the rewritten catalog to the VM:
  # the encoded RITE and decoded instructions deliberately differ here.
  class DynamicSendAotBridge
    # Expand only the AOT catalog. Original registers evaluate the name and
    # receiver once. Each selected arm performs an ordinary zero-argument call.
    def self.expand_names!(copy,records)
      records.each_value do |record|
        old=record.fetch('instructions');next unless old.any?{|ins|ins['ruby_name_dispatch']}
        temp=record.fetch('nregs');record['nregs']+=1
        expanded=[];entries={};jumps={};old_end=record.fetch('ilen')
        old.each_with_index do |ins,index|
          entries[ins['pc']]=expanded.length
          next_pc=old[index+1]&.fetch('pc') || old_end
          if (plan=ins.delete('ruby_name_dispatch'))
            arm_branches=[];exit_branches=[]
            plan['names'].each_with_index do |name,arm_index|
              arm_branches.each{|branch|jumps[branch.object_id]=expanded.length};arm_branches=[]
              sym=record['symbols'].index(name) || record['symbols'].length.tap{record['symbols']<<name}
              last=arm_index==plan['names'].length-1
              expanded << {'op'=>last ? 'APPNAMEGUARD' : 'APPNAMEIS','args'=>[temp,ins['args'][0]+1,sym],'ruby_name_domain'=>plan['names'],'ruby_source_pc'=>plan['source_pc']}
              unless last
                branch={'op'=>'JMPNOT','args'=>[temp,0]};expanded << branch;arm_branches << branch
              end
              receivers=plan['receiver_types'];targets=plan['targets'].select{|method|method.end_with?("##{name}")}.map{|method|copy['methods'].fetch(method)}.uniq
              arms=receivers.group_by{|value|value['class']}.map{|klass,values|{'class'=>klass,'object_ids'=>values.map{|value|value['object_id']}.uniq.sort,'target_ireps'=>targets}}
              call=Marshal.load(Marshal.dump(ins));call['op']=ins['op']=='SSEND' ? 'SSEND0' : 'SEND0';call['args']=[ins['args'][0],sym];call['ruby_receiver_proof']={'arms'=>arms,'method'=>name};call['ruby_source_pc']=plan['source_pc'];expanded << call
              branch={'op'=>'JMP','args'=>[0]};expanded << branch;exit_branches << branch
            end
            exit_branches.each{|branch|jumps[branch.object_id]=expanded.length}
          else
            item=Marshal.load(Marshal.dump(ins));expanded << item
            if %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(ins['op'])
              operand=%w[JMP JMPUW].include?(ins['op']) ? 0 : 1
              delta=ins['args'][operand];delta-=65536 if delta>=32768
              jumps[item.object_id]=[:old,next_pc+delta]
            end
          end
        end
        entries[old_end]=expanded.length
        expanded.each_with_index do |ins,index|
          ins['pc']=index
          if (destination=jumps[ins.object_id])
            destination=entries.fetch(destination.last) if destination.is_a?(Array)
            operand=%w[JMP JMPUW].include?(ins['op']) ? 0 : 1
            ins['args'][operand]=destination-index-1
            ins['aot_jump_target']=destination
          end
        end
        record.fetch('catch_handlers',[]).each{|handler|%w[begin end target].each{|key|handler[key]=entries.fetch(handler[key])}}
        record['instructions']=expanded;record['ilen']=expanded.length
      end
    end

    def self.apply(snapshot, proof)
      facts=proof['receiver_facts']
      return [nil, []] unless proof['fallback'].nil? && facts&.dig('fixed_point','converged')
      copy=Marshal.load(Marshal.dump(snapshot)); changes=[]
      records=copy.fetch('ireps').to_h{|record|[record.fetch('id'),record]}
      facts.fetch('sites').each do |site|
        # public_send requires a visibility proof, absent from this snapshot.
        next unless %w[send __send__].include?(site['method'])
        names=site['dynamic_names']; target=site['targets']
        next unless names && !names.empty? && target && !target.empty? && target.all?{|name|copy.fetch('methods').key?(name)}
        next unless site.dig('input_fact','complete') && site.dig('name_fact','complete')
        next unless site['receiver_types']&.all?{|value|value['kind']=='instance' && value['class']!='Class'}
        record=records[site['irep']]; next unless record
        ins=record.fetch('instructions').find{|value|value['pc']==site['pc']}
        next unless ins && %w[SEND SSEND].include?(ins['op']) && ins['args'][2]==1
        next unless target.all? do |method|
          entry=records[copy['methods'][method]]&.fetch('instructions')&.first
          entry && entry['op']=='ENTER' && entry['args']==[0]
        end
        receivers=site.fetch('receiver_types')
        if names.length>1
          values=site.dig('name_fact','values')
          next unless values && values.all?{|value|value['class']=='Symbol' && value['literal'].is_a?(String)} && values.map{|value|value['literal']}.uniq.sort==names.uniq.sort
          next unless receivers.all?{|value|value['object_id']}
          ins['ruby_name_dispatch']={'names'=>names.uniq.sort,'receiver_types'=>receivers,'targets'=>target,'source_pc'=>ins['pc']}
          changes << {'irep'=>site['irep'],'pc'=>site['pc'],'from'=>site['method'],'to'=>names.uniq.sort,'targets'=>target}
          next
        end
        # Multiple dispatch targets require a closed, saved identity set.
        next if target.length>1 && !receivers.all?{|value|value['object_id']}

        name=names.first; symbols=record.fetch('symbols'); index=symbols.index(name)
        unless index; index=symbols.length; symbols << name; end
        old=ins['op']; ins['op']=old=='SSEND' ? 'SSEND0' : 'SEND0'; ins['args']=[ins['args'][0],index]
        receivers=site.fetch('receiver_types')
        if receivers.length==1 && (oid=receivers.first['object_id'])
          object=copy.fetch('objects').find{|value|value['id']==oid}
          if object && object['kind']=='Instance' && object['class']==receivers.first['class']
            ins['ruby_receiver_proof']={'object_id'=>oid,'class'=>object['class'],'target_irep'=>copy['methods'][target.first],'method'=>name}
          end
        end
        if receivers.length>1 && receivers.map{|value|value['class']}.uniq.length==1 && receivers.all?{|value|value['object_id']}
          ids=receivers.map{|value|value['object_id']}.uniq.sort
          objects=ids.map{|oid|copy.fetch('objects').find{|value|value['id']==oid}}
          if objects.all?{|object|object && object['kind']=='Instance' && object['class']==receivers.first['class']}
            ins['ruby_receiver_proof']={'object_ids'=>ids,'class'=>receivers.first['class'],'target_irep'=>copy['methods'][target.first],'method'=>name}
          end
        end
        if receivers.map{|value|value['class']}.uniq.length>1 && receivers.all?{|value|value['object_id']}
          arms=receivers.group_by{|value|value['class']}.map do |klass,values|
            ids=values.map{|value|value['object_id']}.uniq.sort
            matches=target.select{|method|method.end_with?("##{name}")}
            # Owner ancestry is rechecked by the backend; include exactly the
            # reached Ruby targets instead of guessing an owner from a class.
            {'class'=>klass,'object_ids'=>ids,'target_ireps'=>matches.map{|method|copy['methods'][method]}.uniq.sort}
          end
          ins['ruby_receiver_proof']={'arms'=>arms,'method'=>name}
        end
        changes << {'irep'=>site['irep'],'pc'=>site['pc'],'from'=>site['method'],'to'=>name,'target'=>target.first}
      end
      unless changes.empty?
        facts.dig('fact_flow','methods')&.each do |id,flow|
          entry=flow.dig('entry',0) || flow.dig('entry','0');record=records[id.to_i]
          next unless record && entry && entry['complete'] && entry['state']=='known' && !entry['values'].empty?
          values=entry['values']
          next unless values.all?{|value|value['kind']=='instance' && value['object_id'] && copy['objects'].any?{|object|object['id']==value['object_id'] && object['kind']=='Instance' && object['class']==value['class']}}
          record['ruby_self_receiver_proof']=values.map{|value|value.slice('object_id','class')}
        end
      end
      expand_names!(copy,records)
      [copy,changes]
    end
  end
end
