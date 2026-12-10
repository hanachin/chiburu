# frozen_string_literal: true
module ChiburuPrototype
  # A closed, deliberately narrow entry into the existing Ruby Array#find body.
  # Its loop, yield, heap reads and control exits use the ordinary AOT solver.
  module CoreFindAot
    def self.admitted?(snapshot,copy,core)
      return false unless copy['core_methods']['Array#find'] && copy['builtin_semantics']=='sealed-core-v1'
      return false unless copy['classes'].dig('Kernel','builtin') && !copy['classes'].dig('Kernel','reopened')
      return false if copy['methods'].keys.any?{|key|key=='Array#find' || key.end_with?('#block_given?')}
      ids={};queue=copy['methods'].values+copy['objects'].filter_map{|object|object['irep']}
      until queue.empty?
        id=queue.pop;next if core[id] || ids[id]
        ids[id]=true;queue.concat(copy['ireps'].fetch(id).fetch('children',[]))
      end
      calls=[]
      ids.each_key do |id|
        record=copy['ireps'].fetch(id)
        record['instructions'].each_with_index do |ins,index|
          return false if GenericReachability::MUTABLE_WORLD.include?(ins['op'])
          next unless GenericReachability::SENDS.include?(ins['op'])
          name=record['symbols'][ins['args'][1]]
          return false if GenericReachability::REFLECTION.include?(name)
          next unless name=='find'
          return false unless ins['op']=='SENDB' && ins['args'][2]==0 && index>0
          definition=record['instructions'][index-1]
          return false unless definition['op']=='BLOCK' && definition['args'][0]==ins['args'][0]+1
          block=copy['ireps'].fetch(record['children'].fetch(definition['args'][1]))
          # Captured writes do not yet converge; nonlocal returns require an
          # additional cross-receiver activation proof. Refuse both forms.
          pending=[block];seen={}
          until pending.empty?
            child=pending.pop;next if seen[child['id']]
            seen[child['id']]=true
            return false if child['instructions'].any?{|i|%w[SETUPVAR RETURN_BLK].include?(i['op'])}
            pending.concat(child['children'].map{|id|copy['ireps'].fetch(id)})
          end
          calls << ins
        end
      end
      !calls.empty? && PackFormatSpecialization.pinned_library?(snapshot)
    end

    def self.specialize!(record)
      record['aot_core_method']='Array#find'
      # Pinned method bytecode, zero arguments, and a direct literal block are
      # proved above. Reuse the positional binder; specialize only that entry.
      generator=WatGenerator.allocate
      generator.send(:app_lower_positional_entry!,record,0)
      list=record['instructions']
      nil_slots=list.select{|i|i['op']=='LOADNIL'}.map{|i|i['args'][0]}
      unless nil_slots.include?(1) && list.none?{|i|i['args'][0]==1 && !%w[LOADNIL ENTER].include?(i['op'])}
        raise Unsupported,'find default slot changed'
      end
      list.each_with_index do |ins,index|
        # mruby OP_RETURN_BLK takes NORMAL_RETURN for strict method Procs.
        # Only this method root is changed, never the caller's literal block.
        ins['op']='RETURN' if ins['op']=='RETURN_BLK'
        if %w[SSEND SSEND0].include?(ins['op']) && record['symbols'][ins['args'][1]]=='block_given?'
          ins['op']='LOADTRUE';ins['args']=[ins['args'][0]];ins.delete('core_operation')
        elsif ins['op']=='MOVE' && ins['args'][1]==1
          ins['op']='LOADNIL';ins['args']=[ins['args'][0]]
        end
        if ins['core_operation']=='__core_nil' && index>0 && list[index-1]['op']=='LOADNIL' && list[index-1]['args'][0]==ins['args'][0]
          ins['op']='LOADTRUE';ins['args']=[ins['args'][0]];ins.delete('core_operation')
        end
        branch=list[index+1]
        if branch && branch['args'][0]==ins['args'][0] && ins['op']=='LOADTRUE' && branch['op']=='JMPNOT'
          branch.merge!('op'=>'NOP','args'=>[])
          next
        end
        next unless branch && branch['args'][0]==ins['args'][0] &&
          ((ins['op']=='LOADTRUE' && branch['op']=='JMPIF') || (ins['op']=='LOADNIL' && branch['op']=='JMPNIL'))
        target=generator.send(:jump_target,branch,list[index+2]&.fetch('pc') || record['ilen'])
        branch.merge!('op'=>'JMP','args'=>[0],'aot_jump_target'=>target)
      end
      generator.send(:app_prune_positional_entry!,record)
    end
  end
end
