# frozen_string_literal: true
module ChiburuPrototype
  class MissingMethodAotLowering
    # Closed selector proof only: argument values remain guest values. Registers
    # carry references to array identities so writes through aliases invalidate
    # or update the same head fact. Joins retain only equal facts.
    def missing_selector_flow(record)
      return {} unless record['missing_rest_selector_entry']
      return {} unless record.fetch('catch_handlers',[]).empty?
      list=record['instructions']
      # A repeated allocation site can denote several live arrays. Until that
      # cardinality is represented here, never make a strong head update in a loop.
      return {} if list.each_with_index.any?{|op,i|%w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(op['op']) && (op['aot_jump_target'] || @generator.jump_target(op,list[i+1]&.fetch('pc') || record['ilen']))<=op['pc']}
      by_pc=list.to_h{|op|[op['pc'],op]}
      following=list.each_with_index.to_h{|op,i|[op['pc'],list[i+1]&.fetch('pc') || record['ilen']]}
      name=record['missing_method_specialization']['selector']
      dynamic=record['missing_rest_selector_dynamic']
      states={list.first['pc']=>[dynamic ? {1=>[:array,:entry]} : {1=>[:symbol,name]},dynamic ? {entry:[name,nil]} : {}]}
      queue=states.keys;steps=0
      until queue.empty?
        raise Unsupported,'missing selector flow budget exceeded' if (steps+=1)>10000
        pc=queue.shift;op=by_pc[pc];next unless op
        regs,heap=Marshal.load(Marshal.dump(states[pc]));a,b,c=op['args'];kind=op['op']
        array=lambda{|reg|fact=regs[reg];fact && fact[0]==:array ? heap[fact[1]] : nil}
        scalar=lambda{|reg,type|fact=regs[reg];fact && fact[0]==type ? fact[1] : nil}
        make=lambda{|head,len|heap[pc]=[head,len];regs[a]=[:array,pc]}
        write=lambda do |target,index,value|
          item=array.call(target)
          if item
            index+=item[1] if index && index<0 && item[1]
            item[0]=index==0 && value && value[0]==:symbol ? value[1] : nil if index.nil? || index<=0
            item[1]=[item[1],index+1].max if item[1] && index && index>=0
            item[1]=nil if index.nil?
          end
        end
        case kind
        when 'ENTER','NOP','DEBUG','JMP','JMPUW','JMPIF','JMPNOT','JMPNIL','RETURN','RETSELF','RETNIL'
        when 'MOVE' then regs[a]=regs[b]
        when 'LOADSYM' then regs[a]=[:symbol,record['symbols'][b]]
        when 'LOADNIL' then regs[a]=[:nil,nil]
        when /\ALOADI/ then regs[a]=[:integer,@generator.app_integer_definition(op)]
        when 'ARRAY','ARRAY2'
          start,count=kind=='ARRAY' ? [a,b] : [b,c]
          make.call(count>0 ? scalar.call(start,:symbol) : nil,count)
        when 'ARYCAT'
          left=array.call(a);right=array.call(a+1)
          if regs[a]&.first==:nil
            make.call(right && right[0],right && right[1])
          elsif left
            left[0]=right && right[0] if left[1]==0
            left[1]=left[1] && right && right[1] ? left[1]+right[1] : nil
          else regs.delete(a) end
        when 'ARYPUSH'
          item=array.call(a)
          if item
            item[0]=scalar.call(a+1,:symbol) if item[1]==0
            item[1]+=b if item[1]
          end
        when 'SETIDX' then write.call(a,scalar.call(a+1,:integer),regs[a+2])
        when 'ASET' then write.call(b,c,regs[a])
        when 'GETIDX','GETIDX0'
          operands=@generator.index_read_operands(op);item=array.call(operands[:receiver]);index=operands[:key_constant] || scalar.call(operands[:key_register],:integer)
          regs[a]=item && index==0 && item[0] ? [:symbol,item[0]] : nil
        when 'ARGARY'
          front=(b>>11)&63;rest=(b>>10)&1;post=(b>>5)&31
          item=rest==1 ? array.call(front+1) : nil
          head=front>0 ? scalar.call(1,:symbol) : item && item[0]
          len=rest==0 ? front+post : item && item[1] && front+post+item[1]
          make.call(head,len)
        when *SENDS
          selector=record['symbols'][b];item=array.call(a);count=kind.end_with?('0') ? 0 : c
          if item && lookup('Array',selector).nil? && selector=='[]=' && count==2
            write.call(a,scalar.call(a+1,:integer),regs[a+2]);regs[a]=regs[a+2]
          elsif item && lookup('Array',selector).nil? && %w[<< push].include?(selector) && count==1
            item[0]=scalar.call(a+1,:symbol) if item[1]==0
            item[1]+=1 if item[1]
          elsif item && lookup('Array',selector).nil? && selector=='clear' && count==0
            item[0]=nil;item[1]=0
          elsif item && lookup('Array',selector).nil? && selector=='unshift' && count==1
            item[0]=scalar.call(a+1,:symbol);item[1]+=1 if item[1]
          elsif item && lookup('Array',selector).nil? && %w[shift pop].include?(selector) && count==0
            item[0]=nil if selector=='shift' || item[1].nil? || item[1]<=1
            item[1]=[item[1]-1,0].max if item[1]
            regs.delete(a)
          elsif item && lookup('Array',selector).nil? && selector=='dup' && count==0
            make.call(*item)
          elsif item && lookup('Array',selector).nil? && selector=='[]' && count==1
            regs[a]=scalar.call(a+1,:integer)==0 && item[0] ? [:symbol,item[0]] : nil
          elsif item && lookup('Array',selector).nil? && %w[length size].include?(selector) && count==0
            regs[a]=item[1] ? [:integer,item[1]] : nil
          else
            heap.each_value{|fact|fact[0]=nil;fact[1]=nil};regs.delete(a)
          end
        when 'BLOCK','LAMBDA','BLKCALL','SUPER','SETUPVAR','SETIV'
          heap.each_value{|fact|fact[0]=nil;fact[1]=nil};regs.delete(a) if %w[BLOCK LAMBDA BLKCALL SUPER].include?(kind)
        else regs.delete(a)
        end
        next_pc=following[pc]
        targets=case kind
        when 'RETURN','RETURN_BLK','BREAK','RETSELF','RETNIL' then []
        when 'JMP','JMPUW' then [op['aot_jump_target'] || @generator.jump_target(op,next_pc)]
        when 'JMPIF','JMPNOT','JMPNIL' then [next_pc,op['aot_jump_target'] || @generator.jump_target(op,next_pc)]
        else [next_pc] end
        targets.each do |target|
          next unless by_pc[target]
          joined=if states[target]
            old_regs,old_heap=states[target]
            [old_regs.select{|reg,fact|regs[reg]==fact},old_heap.filter_map{|id,fact|[id,[fact[0]==heap[id]&.[](0) ? fact[0] : nil,fact[1]==heap[id]&.[](1) ? fact[1] : nil]] if heap[id]}.to_h]
          else [regs,heap] end
          next if states[target]==joined
          states[target]=joined;queue << target
        end
      end
      list.select{|op|op['op']=='SUPER' && (op['args'][1]&15)==15}.to_h do |op|
        regs,heap=states[op['pc']];fact=regs && regs[op['args'][0]+1];item=fact && fact[0]==:array && heap[fact[1]]
        [op['pc'],item && {name:item[0],argc:item[1]}]
      end
    end
  end
end
