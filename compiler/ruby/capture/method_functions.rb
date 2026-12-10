# frozen_string_literal: true
require_relative 'runtime_edit'
module ChiburuPrototype
  module RubyIR
    # Reviewed producer adapters; retain lookup, invocation and builder logic.
    module MethodFunctions
    def initializer_method_compose(left_ref,right_ref,operator,record,ins)
      left=obj(left_ref)['method_value'] || obj(left_ref);right=obj(right_ref)['method_value'] || obj(right_ref)
      first=operator=='<<' ? right : left
      if first['native'] || !first['irep']
        # Native entry metadata is not represented by an IREP. Use a
        # forwarding signature that accepts every channel; the captured
        # Method performs the authoritative native arity/keyword checks.
        source_aspec=(1<<12)|(1<<1)|1
        names=[]
      else
        source_code=@rite.records.fetch(first.fetch('irep'))
        source_aspec=source_code.fetch(:instructions).first.fetch(:args).first
        names=source_code[:local_names] || []
      end
      spec=ClosureValues::PositionalEntry.decode(source_aspec)
      pack=((spec[:required]+spec[:optional])<<11)|(spec[:rest]<<10)|(spec[:post]<<5)|((spec[:keywords]>0 || spec[:keyword_rest]>0) ? 16 : 0)
      left_slot=initializer_api_slot(record,left_ref);right_slot=initializer_api_slot(record,right_ref)
      id=@rite.records.length
      max_pos=spec[:required]+spec[:optional]+spec[:rest]+spec[:post]
      base=max_pos+2;first_reg=base+3;array_reg=first_reg+1
      body=[{op:'ENTER',args:[source_aspec|1]},{op:'ARGARY',args:[base,pack|(1<<30)]},
        {op:'GETUPVAR',args:[first_reg,operator=='<<' ? right_slot : left_slot,0]},
        {op:'MOVE',args:[array_reg,base]}]
      keyworded=spec[:keywords]>0 || spec[:keyword_rest]>0
      if keyworded
        body<<{op:'MOVE',args:[array_reg+1,base+1]}
        body<<{op:'MOVE',args:[array_reg+2,base+2]}
      else
        body<<{op:'MOVE',args:[array_reg+1,base+1]}
      end
      body<<{op:'SENDB',args:[first_reg,0,keyworded ? 255 : 15]}
      next_reg=first_reg
      body<<{op:'MOVE',args:[next_reg+1,first_reg]}
      body<<{op:'GETUPVAR',args:[next_reg,operator=='<<' ? left_slot : right_slot,0]}
      body<<{op:'SEND',args:[next_reg,0,1]}
      body<<{op:'RETURN',args:[next_reg]}
      spec[:optional].times{body.insert(1,{op:'JMP',args:[0]})}
      runtime_functions.append_owned([{id:0,nlocals:next_reg+2,nregs:[next_reg+4,array_reg+4].max,ilen:body.length,instructions:body.each_with_index{|entry,pc|entry[:pc]=pc},symbols:['call'],pool:[],children:[],catch_handlers:[],local_names:names}],parent_id:record[:id],update_rlen:false)
      runtime_functions.rewrite_instruction(record[:id],ins[:pc],op:'LAMBDA',args:[ins[:args][0],record[:children].length-1],proc_api_strict:first.fetch('strict',true))
      @initializer_capture_slots=nil
      initializer_closure(@initializer_frames.last,id,first.fetch('strict',true))
    end
    def initializer_method_proc(method,record,ins)
      if method['descriptor']
        descriptor=obj(method['descriptor']);value=descriptor.fetch('method_value')
        if value['native']
          required=method_value_arity(value);optional=0;names=Array.new(required+1)
          unsupported(record,ins,'native Method#to_proc requires fixed positional native method') unless (0..14).cover?(required)
        else
          code=@rite.records.fetch(value.fetch('irep'));spec=ProcMetadata.spec(code)
          if spec.values_at(:rest,:post,:keywords,:keyword_rest,:block).any?(&:positive?)
            return initializer_method_proc_forwarder(method,record,ins,code,spec)
          end
          required=spec[:required];optional=spec[:optional];names=code[:local_names] || Array.new(required+optional+1)
        end
        context=initializer_method_proc_context(record,method['descriptor'],ins);slot=context[:slot];maximum=required+optional;base=maximum+2
        body=[{op:'ENTER',args:[(required<<18)|(optional<<13)]}]
        (optional+1).times{body<<{op:'JMP',args:[0]}} if optional>0
        branches=[]
        (0..optional).each do |supplied|
          branches<<body.length;argc=required+supplied
          body<<{op:'GETUPVAR',args:[base,slot,0]}
          argc.times{|index|body<<{op:'MOVE',args:[base+1+index,index+1]}}
          body<<{op:argc.zero? ? 'SEND0' : 'SEND',args:argc.zero? ? [base,0] : [base,0,argc]}
          body<<{op:'RETURN',args:[base]}
        end
        branches.each_with_index{|pc,index|body[index+1][:aot_jump_target]=pc} if optional>0
        id=@rite.records.length;parent=initializer_method_proc_container(record,context)
        runtime_functions.append_owned([{id:0,nlocals:maximum+2,nregs:maximum*2+4,ilen:body.length,instructions:body.each_with_index.map{|entry,pc|entry.merge(pc:pc)},symbols:['call'],pool:[],children:[],catch_handlers:[],local_names:names}],parent_id:parent[:id],update_rlen:false)
        unless ins[:implicit_block_conversion]
          runtime_functions.rewrite_instruction(parent[:id],ins[:pc],op:'LAMBDA',args:[ins[:args][0],parent[:children].length-1],proc_api_strict:true)
        end
        @initializer_capture_slots=nil
        return initializer_method_proc_closure(@initializer_frames.last,id,true,context)
      end
      code=@rite.records.fetch(method['irep']);spec=ProcMetadata.spec(code)
      unsupported(record,ins,'Method forwarding requires fixed positional source entry') unless spec.values_at(:rest,:post,:keywords,:keyword_rest,:block).all?(&:zero?)
      argc=spec[:required];records=RuntimeEdit.new(runtime_functions)
      # The legacy copy precedes initializer_api_slot. Preserve this snapshot
      # order: the live parent may change while the builder sees its old form.
      records.fetch(record[:id])
      context=initializer_method_proc_context(record,method['receiver'],ins,records);slot=context[:slot];parent=records.fetch(record[:id]);container=context[:holder_id] ? records.fetch(context[:holder_id]) : parent;id=@rite.records.length
      receiver=obj(method['receiver']) || {'class'=>core_class(method['receiver']),'id'=>0}
      source=records.fetch(method['irep'])
      if spec[:optional]>0
        unsupported(record,ins,'optional Method forwarding currently requires root self') unless method['receiver']==@initializer_frames.last[:self]
        source=source.merge('proc_api_direct_body'=>true)
      end
      wrapper,index=ProcCurryBuilder.new(records).method_proc(container,source,receiver,slot,method['method'],method['irep'])
      unless ins[:implicit_block_conversion]
        parent['instructions'].find{|op|op['pc']==ins[:pc]}.merge!('op'=>'LAMBDA','args'=>[ins[:args][0],index])
      end
      records.commit!
      id=wrapper['id']
      @initializer_capture_slots=nil
      initializer_method_proc_closure(@initializer_frames.last,id,true,context)
    end
    def initializer_method_proc_forwarder(method,record,ins,code,spec)
      descriptor=method.fetch('descriptor')
      context=initializer_method_proc_context(record,descriptor,ins);slot=context[:slot]
      aspec=code.fetch(:instructions).first.fetch(:args).first
      required,optional,rest,post=spec.values_at(:required,:optional,:rest,:post)
      has_keywords=spec[:keywords].positive? || spec[:keyword_rest].positive?
      has_block=true
      wrapper_aspec=aspec | 1 # The Proc accepts a caller block even when the source method has no &block local.
      pack=((required+optional)<<11)|(rest<<10)|(post<<5)|(has_keywords ? 16 : 0)
      max_pos=required+optional+rest+post
      base=max_pos+2;receiver=base+3;array_arg=receiver+1
      body=[{op:'ENTER',args:[wrapper_aspec]},{op:'ARGARY',args:[base,pack|(1<<30)]},
        {op:'GETUPVAR',args:[receiver,slot,0]},
        {op:'MOVE',args:[array_arg,base]}]
      keyword_arg=nil;block_arg=nil
      if has_keywords
        keyword_arg=array_arg+1;block_arg=array_arg+2
        body << {op:'MOVE',args:[keyword_arg,base+1]}
        body << {op:'MOVE',args:[block_arg,base+2]} if has_block
      elsif has_block
        block_arg=array_arg+1
        body << {op:'MOVE',args:[block_arg,base+1]}
      end
      call_args=[receiver,0,has_keywords ? 255 : 15]
      body << {op:has_block ? 'SENDB' : 'SEND',args:call_args}
      body << {op:'RETURN',args:[receiver]}
      optional.times{body.insert(1,{op:'JMP',args:[0]})}
      id=@rite.records.length;container=initializer_method_proc_container(record,context)
      body.find{|entry|%w[SEND SENDB].include?(entry[:op])}[:args][1]=0
      runtime_functions.append_owned([{id:0,nlocals:receiver+1,nregs:array_arg+4,ilen:body.length,
        instructions:body.each_with_index.map{|entry,pc|entry.merge(pc:pc)},symbols:['call'],pool:[],children:[],catch_handlers:[],
        local_names:code[:local_names],method_proc:true,method_proc_forwarding:true,
        method_proc_source_aspec:aspec,method_proc_slot:slot}],parent_id:container[:id],update_rlen:false)
      unless ins[:implicit_block_conversion]
        runtime_functions.rewrite_instruction(record[:id],ins[:pc],op:'LAMBDA',args:[ins[:args][0],record[:children].length-1],proc_api_strict:true)
      end
      @initializer_capture_slots=nil
      initializer_method_proc_closure(@initializer_frames.last,id,true,context)
    end
    def initializer_method_proc_context(record,value,ins,records=@rite.records)
      # Private builder views keep the original helper's publication semantics.
      return super unless records.equal?(@rite.records) && ins[:implicit_block_conversion]
      holder={id:0,nlocals:2,nregs:3,ilen:3,
        instructions:[{op:'ENTER',args:[1<<18],pc:0},
          {op:'LAMBDA',args:[2,0],pc:1,proc_api_strict:true},
          {op:'RETURN',args:[2],pc:2}],symbols:[],pool:[],children:[],
        catch_handlers:[],local_names:[nil],method_proc_capture_holder:true}
      holder_id=runtime_functions.append_owned([holder],parent_id:record[:id],update_rlen:false)
      @initializer_capture_slots=nil
      {slot:1,holder_id:holder_id,value:value}
    end
    end
  end
end
