# frozen_string_literal: true
module ChiburuPrototype
  module ProcApiBuilder
    def proc_api_child(record,body,arity,nlocals: nil,nregs: nil,names: nil,extra: {})
      id=@ireps.length
      child={'id'=>id,'nlocals'=>nlocals || arity+2,'nregs'=>nregs || arity*2+4,'ilen'=>body.length,'instructions'=>body.each_with_index.map{|ins,pc|ins.merge('pc'=>pc)},
        'symbols'=>[],'pool'=>[],'children'=>[],'catch_handlers'=>[],'local_names'=>names || []}.merge(extra)
      @ireps<<child;record['children']<<id
      [child,record['children'].length-1]
    end
    def proc_api_clone_body(parent,code)
      child=Marshal.load(Marshal.dump(code));child['id']=@ireps.length;child['children']=[]
      @ireps<<child;parent['children']<<child['id'];index=parent['children'].length-1
      code['children'].each{|id|proc_api_clone_body(child,@ireps.fetch(id))}
      [child,index]
    end
    def proc_api_method_wrapper(parent,code,receiver,slot,selector,target)
      if code['proc_api_direct_body']
        child,index=proc_api_clone_body(parent,code);child['method_proc']=true
        return [child,index]
      end
      spec=ProcMetadata.spec(code);required=spec[:required];optional=spec[:optional];maximum=required+optional;base=maximum+2
      if spec.values_at(:rest,:post,:keywords,:keyword_rest).any?(&:positive?)
        source_aspec=code.fetch('instructions').first.fetch('args').first
        has_keywords=spec[:keywords].positive? || spec[:keyword_rest].positive?
        pack=((required+optional)<<11)|(spec[:rest]<<10)|(spec[:post]<<5)|(has_keywords ? 16 : 0)
        base=required+optional+spec[:rest]+spec[:post]+2
        method_receiver=base+3;array_arg=method_receiver+1
        body=[{'op'=>'ENTER','args'=>[source_aspec|1]}, {'op'=>'ARGARY','args'=>[base,pack|(1<<30)]},
          {'op'=>'GETUPVAR','args'=>[method_receiver,slot,0]}, {'op'=>'MOVE','args'=>[array_arg,base]}]
        if has_keywords
          body << {'op'=>'MOVE','args'=>[array_arg+1,base+1]}
          body << {'op'=>'MOVE','args'=>[array_arg+2,base+2]}
          encoded=255
        else
          body << {'op'=>'MOVE','args'=>[array_arg+1,base+1]}
          encoded=15
        end
        body << {'op'=>'SENDB','args'=>[method_receiver,0,encoded],
          'ruby_receiver_proof'=>{'class'=>receiver['class'],'object_ids'=>[receiver['id']],'target_irep'=>target,'method'=>selector}}
        body << {'op'=>'RETURN','args'=>[method_receiver]}
        child,index=proc_api_child(parent,body,maximum,nregs:array_arg+4,names:code['local_names'],extra:{'method_proc'=>true,'method_proc_forwarding'=>true,'method_proc_source_aspec'=>source_aspec})
        child['symbols']=[selector]
        return [child,index]
      end
      source_aspec=code.fetch('instructions').first.fetch('args').first
      body=[{'op'=>'ENTER','args'=>[source_aspec|1]}]
      (optional+1).times{body<<{'op'=>'JMP','args'=>[0]}} if optional>0
      branches=[]
      (0..optional).each do |supplied|
        branches<<body.length;argc=required+supplied
        body<<{'op'=>'GETUPVAR','args'=>[base,slot,0]}
        argc.times{|index|body<<{'op'=>'MOVE','args'=>[base+1+index,index+1]}}
        body << {'op'=>'MOVE','args'=>[base+argc+1,maximum+1]}
        call={'op'=>'SENDB','args'=>[base,0,argc],
          'ruby_receiver_proof'=>{'class'=>receiver['class'],'object_ids'=>[receiver['id']],'target_irep'=>target,'method'=>selector}}
        body<<call;body<<{'op'=>'RETURN','args'=>[base]}
      end
      branches.each_with_index{|pc,index|body[index+1]['aot_jump_target']=pc} if optional>0
      child,index=proc_api_child(parent,body,maximum,nregs:maximum*2+4,names:code['local_names'],extra:{'method_proc'=>true,'method_proc_forwarding'=>true,'method_proc_source_aspec'=>source_aspec})
      child['symbols']=[selector]
      [child,index]
    end
    # One lexical child per accumulated argument. Multiple arguments are
    # forwarded through that child, rather than cloning every partition tree.
    def proc_api_curry_wrapper(parent,total,prefix,source_slot,strict,forward=false)
      return proc_api_curry_tree_wrapper(parent,total,prefix,source_slot,strict,forward) if total<=5
      remaining=total-prefix;source=total+2;parts=total+3;temporary=2*total+4
      body=[{'op'=>'ENTER','args'=>[(remaining<<13)|(1<<12)]}]
      (remaining+1).times{body<<{'op'=>'JMP','args'=>[0]}}
      child,index=proc_api_child(parent,body,0,nlocals:2*total+4,nregs:3*total+7,extra:{'curried_proc'=>true,'curry_strict'=>strict})
      _,next_index=proc_api_curry_wrapper(child,total,prefix+1,source,strict,forward) if remaining>1
      branches=[]
      (0..remaining).each do |count|
        branches<<child['instructions'].length;ops=[]
        if count.zero?
          ops<<{'op'=>'PROCCOPY','args'=>[temporary]}
        else
          ops<<{'op'=>'GETUPVAR','args'=>[source,source_slot,0]}
          prefix.times{|i|ops<<{'op'=>'GETUPVAR','args'=>[parts+i,parts+i,0]}}
          ops<<{'op'=>'MOVE','args'=>[parts+prefix,1]}
          ops<<{'op'=>'PROCCURRYLIMIT','args'=>[remaining+1],'curry_strict'=>strict && !forward,'curry_total'=>total} if count==remaining
          if remaining==1
            ops<<{'op'=>'MOVE','args'=>[temporary,source]}
            total.times{|i|ops<<{'op'=>'MOVE','args'=>[temporary+i+1,parts+i]}}
            ops<<{'op'=>'SEND','args'=>[temporary,0,total]}.merge(forward ? {'curry_rest_register'=>remaining+1} : {})
          else
            ops<<{'op'=>'LAMBDA','args'=>[temporary,next_index],'proc_api_strict'=>strict}
            if count>1
              (count-1).times{|i|ops<<{'op'=>'MOVE','args'=>[temporary+i+1,i+2]}}
              ops<<{'op'=>'SEND','args'=>[temporary,0,count-1]}.merge(forward && count==remaining ? {'curry_rest_register'=>remaining+1} : {})
            end
          end
        end
        ops<<{'op'=>'RETURN','args'=>[temporary]}
        ops.each{|op|child['instructions']<<op.merge('pc'=>child['instructions'].length)}
      end
      child['symbols']=['call']
      branches.each_with_index{|pc,i|child['instructions'][i+1]['aot_jump_target']=pc}
      child['ilen']=child['instructions'].length
      [child,index]
    end
    def proc_api_curry_tree_wrapper(parent,total,prefix,source_slot,strict,forward=false)
      remaining=total-prefix;source=total+2;parts=total+3;temporary=2*total+4
      body=[{'op'=>'ENTER','args'=>[(remaining<<13)|(1<<12)]}]
      (remaining+1).times{body<<{'op'=>'JMP','args'=>[0]}}
      child,index=proc_api_child(parent,body,0,nlocals:2*total+4,nregs:3*total+7,extra:{'curried_proc'=>true,'curry_strict'=>strict})
      branches=[]
      (0..remaining).each do |count|
        branches<<child['instructions'].length
        ops=[]
        if count.zero? && remaining>0
          ops<<{'op'=>'PROCCOPY','args'=>[temporary]};ops<<{'op'=>'RETURN','args'=>[temporary]}
        else
          ops<<{'op'=>'GETUPVAR','args'=>[source,source_slot,0]}
          prefix.times{|i|ops<<{'op'=>'GETUPVAR','args'=>[parts+i,parts+i,0]}}
          count.times{|i|ops<<{'op'=>'MOVE','args'=>[parts+prefix+i,i+1]}}
          if prefix+count==total
            ops<<{'op'=>'PROCCURRYLIMIT','args'=>[remaining+1],'curry_strict'=>strict && !forward,'curry_total'=>total}
            ops<<{'op'=>'MOVE','args'=>[temporary,source]}
            total.times{|i|ops<<{'op'=>'MOVE','args'=>[temporary+i+1,parts+i]}}
            ops<<{'op'=>'SEND','args'=>[temporary,0,total]}.merge(forward ? {'curry_rest_register'=>remaining+1} : {});ops<<{'op'=>'RETURN','args'=>[temporary]}
            child['symbols']=['call']
          else
            _,next_index=proc_api_curry_tree_wrapper(child,total,prefix+count,source,strict,forward)
            ops<<{'op'=>'LAMBDA','args'=>[temporary,next_index],'proc_api_strict'=>strict};ops<<{'op'=>'RETURN','args'=>[temporary]}
          end
        end
        ops.each{|op|child['instructions']<<op.merge('pc'=>child['instructions'].length)}
      end
      branches.each_with_index{|pc,i|child['instructions'][i+1]['aot_jump_target']=pc}
      child['ilen']=child['instructions'].length
      [child,index]
    end
  end
  class ProcCurryBuilder
    include ProcApiBuilder
    def initialize(records);@ireps=records;end
    def build(parent,total,slot,strict,forward=false);proc_api_curry_wrapper(parent,total,0,slot,strict,forward);end
    def method_proc(parent,code,receiver,slot,selector,target);proc_api_method_wrapper(parent,code,receiver,slot,selector,target);end
  end
end
