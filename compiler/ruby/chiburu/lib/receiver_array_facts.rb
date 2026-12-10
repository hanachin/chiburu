# frozen_string_literal: true
module ChiburuPrototype
  # Allocation summaries are shared by every alias and joined across calls.
  # Only native storage operations retain content proofs; opaque escapes widen.
  module ReceiverArrayFacts
    def integer_constant(value)
      AnalysisFact.known([{'class'=>'Integer','kind'=>'instance','integer_literal'=>value}])
    end
    def complete_optional_slots(record,incoming,count)
      if count && rest_entry?(record)
        mandatory=(record['instructions'][0]['args'][0]>>18)&31
        values=((mandatory+1)..count).map{|slot|incoming.fetch(slot){unknown('missing-rest-argument')}}
        incoming.delete_if{|slot,_|slot>mandatory}
        incoming[mandatory+1]=array_value("rest:#{record['id']}",values.reduce(bottom){|a,b|union(a,b)})
        return incoming
      end
      return incoming unless count && optional_entry?(record)
      spec=record['instructions'][0]['args'][0]
      (1..(((spec>>18)&31)+((spec>>13)&31))).each{|slot|incoming[slot] ||= atom('NilClass')}
      incoming
    end
    def argument_entry?(record,count)
      return true if simple_entry?(record,count)
      return count && count>=((record['instructions'][0]['args'][0]>>18)&31) if rest_entry?(record)
      return false unless count && optional_entry?(record)
      spec=record['instructions'][0]['args'][0]
      count.between?((spec>>18)&31,((spec>>18)&31)+((spec>>13)&31))
    end
    def initialize_array_facts
      @array_contents={};@array_fields={}
      @objects.each_value do |object|
        next unless object['kind']=='Array'
        @array_contents["saved:#{object['id']}"]=object.fetch('elements',[]).map{|v|forget_transient_names(fact(v))}.reduce(atom('NilClass')){|a,b|union(a,b)}
      end
    end
    def array_value(token,content,fields: nil)
      @array_contents[token]=union(@array_contents.fetch(token){bottom},forget_transient_names(content))
      if fields
        existing=@array_fields[token]
        @array_fields[token]=fields.each_with_index.to_h{|v,k|[k,existing && existing[k] ? union(existing[k],forget_transient_names(v)) : forget_transient_names(v)]} unless existing==false
      end
      AnalysisFact.known([{'class'=>'Array','kind'=>'instance','array_token'=>token}])
    end
    def array_elements(value)
      domain(value).project do |values|
        values.map{|f|f['class']=='Array' && f['array_token'] ? @array_contents.fetch(f['array_token']){unknown('missing-array-content')} : unknown('unmodeled-array-content')}.reduce(bottom){|a,b|union(a,b)}
      end
    end
    def widen_array_aliases(value)
      queue=(types(value)||[]).filter_map{|f|f['array_token']};seen=[]
      until queue.empty?
        token=queue.shift;next if seen.include?(token);seen<<token
        queue.concat((types(@array_contents.fetch(token){bottom})||[]).filter_map{|f|f['array_token']})
        @array_fields[token]=false
        @array_contents[token]=unknown('opaque-array-escape')
      end
    end
    def array_storage_result(receiver,method,i,regs,record)
      return nil unless bounded?(receiver,method) && types(receiver).all?{|f|f['class']=='Array' && !lookup(dispatch_class(f),method)}
      a=i['args'][0];count=argc(i,record)
      arguments=call_arguments(i,regs,count)
      token="allocation:#{record['id']}:#{i['pc']}"
      case method
      when 'length','size';atom('Integer')
      when 'empty?'
        domain(receiver).project do |values|
          values.map{|f|fields=@array_fields[f['array_token']];fields.is_a?(Hash) ? atom(fields.empty? ? 'TrueClass' : 'FalseClass') : union(atom('TrueClass'),atom('FalseClass'))}.reduce(bottom){|x,y|union(x,y)}
        end
      when '+'
        array_value(token,union(array_elements(receiver),array_elements(arguments[1])))
      when '[]','at'
        content=array_elements(receiver)
        index=types(arguments[1])
        if count==1 && index && index.all?{|f|f['integer_literal'].is_a?(Integer)}
          precise=domain(receiver).project do |values|
            values.map do |f|
              fields=@array_fields[f['array_token']]
              fields.is_a?(Hash) ? index.map{|v|fields.fetch(v['integer_literal']){union(content,atom('NilClass'))}}.reduce(bottom){|x,y|union(x,y)} : union(content,atom('NilClass'))
            end.reduce(bottom){|x,y|union(x,y)}
          end
          return precise
        end
        count==1 && index && index.all?{|f|%w[Integer Float].include?(f['class'])} ? union(content,atom('NilClass')) : union(union(content,atom('NilClass')),array_value(token,content))
      when '[]=','<<','push','append','unshift','prepend'
        added=if method=='[]='
          rhs=arguments[count]
          index=types(arguments[1])
          count==2 && index && index.all?{|f|%w[Integer Float].include?(f['class'])} ? rhs : union(rhs,array_elements(rhs))
        else;count ? arguments.values.reduce(bottom){|x,y|union(x,y)} : unknown('unmodeled-splat-array-write')
        end
        types(receiver).each{|f|@array_fields[f['array_token']]=false if f['array_token']}
        types(receiver).each{|f|array_value(f['array_token'],union(added,atom('NilClass'))) if f['array_token']}
        method=='[]=' ? arguments[count] || unknown('unmodeled-array-write') : domain(receiver)
      when 'clear'
        types(receiver).each{|f|@array_fields[f['array_token']]=false if f['array_token']}
        domain(receiver)
      when 'dup','clone';array_value(token,array_elements(receiver))
      else;nil
      end
    end
    def array_field(value,index)
      domain(value).project do |values|
        values.map do |f|
          fields=@array_fields[f['array_token']]
          fields.is_a?(Hash) && fields[index] ? fields[index] : f['class']=='Array' ? array_elements(AnalysisFact.known([f])) : unknown('unmodeled-enumerator-state-pair')
        end.reduce(bottom){|x,y|union(x,y)}
      end
    end
    def widen_unknown_array_aliases(value)
      if types(value)
        widen_array_aliases(value)
      else
        @array_contents.keys.each{|token|widen_array_aliases(AnalysisFact.known([{'class'=>'Array','kind'=>'instance','array_token'=>token}]))}
      end
    end
    def array_escape_effect(receiver,arguments,method,keys,bindings_safe)
      mutators=%w[[]= << push append unshift prepend concat replace initialize_copy fill map! collect! flatten! compact! reverse! rotate! sort! sort_by! delete delete_at pop shift slice! clear insert]
      if mutators.include?(method) && (!types(receiver) || types(receiver).any?{|f|f['class']=='Array'}) && !bindings_safe
        if types(receiver);widen_array_aliases(receiver)
        else;@array_contents.keys.each{|token|widen_array_aliases(AnalysisFact.known([{'class'=>'Array','kind'=>'instance','array_token'=>token}]))}
        end
      end
      keys.each do |key|
        callee=@records.fetch(@methods.fetch(key))
        if !callee.fetch('children',[]).empty? || !argument_entry?(callee,arguments.length)
          arguments.each_value{|arg|widen_array_aliases(arg)}
        end
      end
    end
    def closure_writes_locals?(record,seen=[])
      return false if seen.include?(record['id'])
      record.fetch('children',[]).any? do |id|
        child=@records.fetch(id)
        child['instructions'].any?{|ins|ins['op']=='SETUPVAR'} || closure_writes_locals?(child,seen+[record['id']])
      end
    end
    def closure_write_slots(record,depth=0,seen=[])
      return [] if seen.include?(record['id'])
      record.fetch('children',[]).flat_map do |id|
        child=@records.fetch(id)
        own=child['instructions'].filter_map{|ins|ins['args'][1] if ins['op']=='SETUPVAR' && ins['args'][2]==depth}
        own+closure_write_slots(child,depth+1,seen+[record['id']])
      end.uniq
    end
    def captured_entry(record,index,regs,entry)
      captured={0=>entry.fetch(0){unknown('unmodeled-block-self')},-2=>entry.fetch(-1){unknown('unmodeled-enclosing-block')}}
      rebound=closure_write_slots(record)
      regs.each do |slot,value|
        next unless slot>=0
        later_write=record['instructions'][(index+1)..].any?{|ins|ins['args'][0]==slot && !%w[ENTER NOP DEBUG JMP JMPIF JMPNOT JMPNIL JMPUW SETIV RETURN RETSELF RETNIL RETTRUE RETFALSE BLKCALL].include?(ins['op'])}
        captured[-100-slot]=rebound.include?(slot) || later_write ? unknown('captured-local-may-be-rebound') : forget_transient_names(value)
      end
      captured
    end
    def branch_registers(record,index,destination,regs,aliases)
      ins=record['instructions'][index];dest=successors(record,index)
      return regs unless %w[JMPIF JMPNOT JMPNIL].include?(ins['op']) && dest.length==2
      take=destination==dest.last
      positive=ins['op']=='JMPNOT' ? !take : take
      source=ins['args'][0]
      related=[source]+aliases.flat_map{|a,b|a==source ? [b] : b==source ? [a] : []}
      result=regs.dup
      related.each do |slot|
        next unless regs.key?(slot)
        result[slot]=domain(regs[slot]).project do |values|
          selected=values.select{|f|(ins['op']=='JMPNIL' ? f['class']=='NilClass' : !%w[NilClass FalseClass].include?(f['class']))==positive}
          AnalysisFact.known(selected)
        end
      end
      refine_class_test(record,index,positive,result)
    end
    # A sealed is_a? result refines the original receiver on each CFG edge.
    # Require an uninterrupted MOVE/GETCONST/SEND/branch chain; a branch into
    # the middle must never turn an unrelated Boolean into a type proof.
    def native_without_singleton_override?(method)
      @snapshot['classes'].none?{|name,klass|klass['singleton_of'] && lookup(name,method)}
    end
    def refine_class_test(record,index,positive,regs)
      return regs unless native_without_singleton_override?('is_a?')
      return regs if index<3 || !%w[JMPIF JMPNOT].include?(record['instructions'][index]['op'])
      move,constant,send,branch=record['instructions'][(index-3)..index]
      return regs unless move['op']=='MOVE' && constant['op']=='GETCONST' && send['op']=='SEND' && send['args'][2]==1 && record['symbols'][send['args'][1]]=='is_a?'
      a=send['args'][0];source=move['args'][1]
      return regs unless move['args'][0]==a && constant['args'][0]==a+1 && branch['args'][0]==a && source!=a && source!=a+1
      values=types(regs[source]);target=record['symbols'][constant['args'][1]]
      return regs unless values && !values.empty? && @snapshot['classes'].key?(target) && values.all?{|f|f['kind']=='instance' && @snapshot['classes'].key?(f['class']) && !lookup(f['class'],'is_a?')}
      @class_test_predecessors||={}
      predecessors=@class_test_predecessors[record['id']] ||= begin
        table=Hash.new{|h,k|h[k]=[]}
        record['instructions'].each_index{|j|successors(record,j).each{|dest|table[dest]<<j}}
        table
      end
      return regs unless ((index-2)..index).all?{|j|predecessors[j]==[j-1]}
      matches=lambda do |name,seen|
        next false if seen.include?(name)
        next true if name==target
        klass=@snapshot['classes'][name];next false unless klass
        parent=@snapshot['classes'].find{|_,c|c['id']==klass['super']}&.first
        ([parent]+klass.fetch('includes',[])+klass.fetch('prepends',[])).compact.any?{|ancestor|matches.call(ancestor,seen+[name])}
      end
      selected=domain(regs[source]).project{|facts|AnalysisFact.known(facts.select{|f|matches.call(f['class'],[])==positive})}
      return nil if selected.complete && selected.values==[]
      regs.merge(source=>selected)
    end
    def literal_branch_successors(record,index,regs)
      ins=record['instructions'][index];dest=successors(record,index)
      return dest unless %w[JMPIF JMPNOT JMPNIL].include?(ins['op']) && dest.length==2
      condition=domain(regs.fetch(ins['args'][0]){unknown('missing-branch-condition')})
      return dest unless condition.complete && condition.values && !condition.values.empty?
      predicates=condition.values.map{|f|ins['op']=='JMPNIL' ? f['class']=='NilClass' : !%w[NilClass FalseClass].include?(f['class'])}.uniq
      return dest unless predicates.length==1
      jump=ins['op']=='JMPNOT' ? !predicates.first : predicates.first
      [jump ? dest.last : dest.first]
    end
  end
end
