# frozen_string_literal: true
require_relative 'closure_values'
require_relative 'app_keyword_entry'

module ChiburuPrototype
  class GuestVM
    class GuestRaised < StandardError
      attr_reader :value, :guest_class
      def initialize(value, guest_class, message)
        @value, @guest_class = value, guest_class
        super(message)
      end
    end
    class GuestControl < Exception
      attr_reader :kind, :value, :target
      def initialize(kind, value, target)
        @kind, @value, @target = kind, value, target
      end
    end

    alias_method :execute_legacy_initializer, :execute
    alias_method :dispatch_legacy_initializer, :dispatch
    alias_method :snapshot_legacy_initializer, :snapshot

    def initialization_closure_reachable?(id, visited = {})
      return false if visited[id]
      visited[id] = true
      record = @rite.records.fetch(id)
      return true if record[:instructions].any? { |ins| %w[BLOCK LAMBDA].include?(ins[:op]) }
      record[:instructions].any? do |ins|
        next false unless %w[SSEND SSEND0 SSENDB].include?(ins[:op])
        target = @methods["App##{symbol(record, ins[:args][1])}"]
        target && initialization_closure_reachable?(target, visited)
      end
    end

    def execute(id, self_value, arguments, closure: nil, block: nil, keywords: [])
      forwarding=@rite.records.fetch(id)
      if forwarding[:method_proc_forwarding]
        closure_object=closure.is_a?(Hash) && closure['ref'] && obj(closure)
        env=closure_object && closure_object['env'].is_a?(Hash) && closure_object['env']['ref'] && obj(closure_object['env'])
        cell=env && env.fetch('cells',[]).find{|slot,_value|slot==forwarding.fetch(:method_proc_slot)}
        cell_object=cell && cell.last.is_a?(Hash) && cell.last['ref'] && obj(cell.last)
        descriptor=cell_object && cell_object['value']
        method_object=descriptor.is_a?(Hash) && descriptor['ref'] && obj(descriptor)
        method=method_object && method_object['method_value']
        raise Unsupported,'Method#to_proc forwarding closure lost its captured Method descriptor' unless method
        return method_value_invoke(method,method.fetch('receiver'),arguments,forwarding,{op:'SEND',args:[0,0,arguments.length],pc:0},block,keywords)
      end
      if @closure_initialization || closure || block || !keywords.empty? || initialization_closure_reachable?(id) || positional_initializer_needed?(id) || keyword_calls_in_initializer?(id) || @rite.records.fetch(id)[:instructions].any?{|ins|ins[:op]=='MATCHERR'}
        @closure_initialization = true
        execute_closure_initializer(id, self_value, arguments, closure: closure, block: block, keywords: keywords)
      else
        execute_legacy_initializer(id, self_value, arguments)
      end
    end

    def keyword_calls_in_initializer?(id)
      @rite.records.fetch(id)[:instructions].any? do |ins|
        %w[SEND SSEND SENDB SSENDB].include?(ins[:op]) && (ins[:args][2] >> 4) != 0
      end
    end

    alias_method :initialize_before_positional_entry, :initialize
    def initialize(bytes)
      initialize_before_positional_entry(bytes)
      closure_class_contract! if @rite.records.any? { |record| positional_initializer_needed?(record[:id]) }
      if @classes['RuntimeError'] && !@closure_classes_registered
        @graph_standard_error_reserved=true
        @classes['StandardError']={'id'=>ClosureValues::CLASS_IDS.fetch('StandardError'),'super'=>@classes.fetch('Exception').fetch('id'),'builtin'=>true}
        @classes['RuntimeError']['super']=@classes.fetch('StandardError').fetch('id')
        @classes['TypeError']['super']=@classes.fetch('StandardError').fetch('id') if @classes['TypeError']
      end
    end

    def positional_initializer_needed?(id)
      enter=@rite.records.fetch(id)[:instructions].first
      enter && enter[:op]=='ENTER' && enter[:args].first != ((enter[:args].first >> 18 & 31) << 18)
    end

    def closure_class_contract!
      return if @closure_classes_registered
      ids = ClosureValues::CLASS_IDS
      ids.each do |name, id|
        if @classes.key?(name)
          raise Unsupported, "Closure requires sealed builtin #{name}" unless @classes[name]['builtin'] && !@classes[name]['reopened']
          if name=='StandardError' && @classes[name]['id']!=id
            collision=@classes.find{|other,value|other!=name && value['id']==id}
            raise Unsupported,"Closure class ID #{id} conflicts with #{collision.first}" if collision
            previous=@classes[name]['id'];@classes[name]['id']=id
            @classes.each_value{|value|value['super']=id if value['super']==previous}
            @graph_standard_error_reserved=true
          end
          next
        end
        collision = @classes.find { |other, value| other != name && value['id'] == id }
        raise Unsupported, "Closure class ID #{id} conflicts with #{collision.first}" if collision
        @classes[name] = { 'id' => id, 'builtin' => true }
      end
      raise Unsupported, 'RuntimeError class contract requires ID 10' unless @classes['RuntimeError']['id'] == 10
      @classes['Proc']['super'] = 1
      @classes['Exception']['super'] = 1
      @classes['StandardError']['super'] = @classes['Exception']['id']
      %w[RuntimeError ArgumentError LocalJumpError].each { |name| @classes[name]['super'] = @classes['StandardError']['id'] }
      @classes['UncaughtThrowError'] ||= {'id'=>@classes.values.map{|entry|entry['id']}.max+1,'super'=>@classes['ArgumentError']['id'],'builtin'=>true}
      @classes['Kernel']['super'] = 1
      @closure_classes_registered = true
    end

    def initializer_capture_slots
      return @initializer_capture_slots if @initializer_capture_slots
      parents = {}
      @rite.records.each { |record| record[:children].each { |child| parents[child] = record[:id] } }
      # RiteBundle places independent source roots and imported core roots
      # below an inert synthetic root. That storage edge is not a lexical
      # Env edge; stop static capture walks at those roots.
      lexical_roots = Array(@source_loader_roots&.values) + Array(@installed_core_roots)
      lexical_roots.each { |root| parents.delete(root) }
      slots = Hash.new { |hash, id| hash[id] = [] }
      @rite.records.each do |record|
        record[:instructions].each do |ins|
          if %w[BLKPUSH ARGARY].include?(ins[:op]) && (ins[:args][1]&15)>0
            spec=ins[:args][1];owner=record[:id];valid_owner=true
            (spec&15).times do
              owner=parents[owner]
              unless owner
                valid_owner=false
                break
              end
            end
            next unless valid_owner
            slot=1+((spec>>11)&63)+((spec>>10)&1)+((spec>>5)&31)+((spec>>4)&1)
            requested = ins[:op]=='ARGARY' ? (1..slot) : [slot]
            slots[owner] |= requested.select { |index| index < @rite.records[owner][:nlocals] }
            next
          end
          next unless %w[GETUPVAR SETUPVAR].include?(ins[:op])
          owner = record[:id]
          valid_owner = true
          (ins[:args][2] + 1).times do
            owner = parents[owner]
            unless owner
              valid_owner = false
              break
            end
          end
          # mruby's uvenv returns no Env for a missing runtime parent. In
          # that case GETUPVAR yields nil and SETUPVAR is a no-op.
          next unless valid_owner
          slot = ins[:args][1]
          unsupported(record, ins, 'capture slot zero is unsupported') unless slot > 0
          # The VM also bounds the operand by the selected Env's nlocals.
          # Do not allocate a speculative cell for an out-of-range slot.
          next unless slot < @rite.records[owner][:nlocals]
          slots[owner] |= [slot]
        end
      end
      @initializer_capture_slots = slots
    end

    def initializer_env(id, parent)
      cells = initializer_capture_slots[id].sort.map { |slot| [slot, allocate('Cell', 'value' => nil)] }
      allocate('Env', 'scope_irep' => id, 'parent' => parent, 'cells' => cells, 'closed' => false)
    end

    def initializer_backref_special(frame, name)
      return [false,nil] unless name=='$~' || name=='$&' || name=='$`' || name=="$'" || name=='$+' || name.match?(/\A\$[1-9]\z/)
      match=(@initializer_backrefs || {})[frame[:backref_owner]]
      return [true,nil] unless match
      value=case name
      when '$~' then match
      when '$&' then core_send(match,'__group',[0])
      when '$`' then core_send(match,'__pre_match',[])
      when "$'" then core_send(match,'__post_match',[])
      when '$+' then core_send(match,'__last_group',[])
      else core_send(match,'__group',[name[1].to_i])
      end
      [true,value]
    end

    def initializer_substitution_backref_owner(record,ins)
      frames=@initializer_frames || []
      sub_index=frames.rindex do |frame|
        key=frame[:method_entry_key]
        key=='String#__string_sub' && @installed_core_methods && @installed_core_methods[key]==frame[:id]
      end
      unsupported(record,ins,'substitution backref helper requires installed String#__string_sub') unless sub_index
      wrapper_index=(0...sub_index).to_a.reverse.find do |index|
        frame=frames[index];key=frame[:method_entry_key]
        %w[String#sub String#sub! String#gsub String#gsub!].include?(key) && @installed_core_methods && @installed_core_methods[key]==frame[:id]
      end
      unsupported(record,ins,'substitution backref helper requires installed String sub/gsub wrapper') unless wrapper_index
      wrapper=frames[wrapper_index]
      if wrapper[:block]
        block=obj(wrapper[:block]);env=block && block['env']
        unsupported(record,ins,'substitution block backref owner is unavailable') unless env && env['ref']
        return (@initializer_backref_owners || {})[env['ref']] || env['ref']
      end
      caller=frames[wrapper_index-1] if wrapper_index>0
      owner=caller && caller[:backref_owner]
      owner ||= wrapper[:backref_owner]
      unsupported(record,ins,'substitution caller backref owner is unavailable') unless owner
      owner
    end

    def initializer_env_cell(env, slot)
      obj(env).fetch('cells').find { |index, _| index == slot }&.last
    end

    def initializer_upvar(frame, record, ins)
      unsupported(record, ins, 'capture slot zero is unsupported') unless ins[:args][1] > 0
      env = frame[:closure] && obj(frame[:closure])['env']
      ins[:args][2].times { env = env && obj(env)['parent'] }
      return nil unless env
      scope_id = obj(env)['scope_irep']
      scope = if scope_id.is_a?(Integer) && scope_id >= 0 && scope_id < @rite.records.length
                @rite.records[scope_id]
              end
      unsupported(record, ins, 'capture Env has invalid lexical scope') unless scope
      return nil unless ins[:args][1] < scope[:nlocals]
      initializer_env_cell(env, ins[:args][1]) || unsupported(record, ins, 'declared capture Cell missing')
    end

    def initializer_exception(name, message)
      closure_class_contract!
      text = allocate('String', 'bytes' => message.b.unpack1('H*'), 'encoding' => 'binary', 'frozen' => false)
      value = allocate('GuestException', 'class' => name, 'message' => text, 'backtrace' => allocate('Array','elements'=>[]))
      GuestRaised.new(value, name, message)
    end

    # Convert the value carried in an RITE block register at a `&value`
    # call site. Nil means there is no block; every other value
    # must implement #to_proc and return a Proc-like callable.
    def initializer_block_to_proc(value, record, ins)
      return nil if value.nil?
      object = value.is_a?(Hash) && value.key?('ref') ? obj(value) : nil
      return value if object && %w[Closure NativeProc].include?(object['kind'])
      if object && object['method_value'] && object['method_value']['bound']
        # `&value` performs an implicit conversion while the current
        # instruction still belongs to the call being made (for example
        # `flat_map(&method(:Array))`). Method#to_proc may synthesize a
        # closure, but must not rewrite that call site as an explicit
        # `method(:name).to_proc` expression would.
        return dispatch(value,'to_proc',[],record,ins.merge(implicit_block_conversion:true))
      end

      # Symbol#to_proc is provided by the normal guest dispatch. For ordinary
      # guest values, make the missing-method case Ruby's block-conversion
      # TypeError rather than leaking an internal Unsupported result.
      value_class = object && object['singleton_class'] || core_class(value)
      if !(value.is_a?(Hash) && value.key?('symbol')) &&
         !definition_ancestors(value_class).any? { |owner| @methods.key?(owner + '#to_proc') }
        raise initializer_exception('TypeError', "wrong argument type #{core_class(value)} (expected Proc)")
      end
      converted = dispatch(value, 'to_proc', [], record, ins)
      converted_object = converted.is_a?(Hash) && converted.key?('ref') ? obj(converted) : nil
      return converted if converted_object && %w[Closure NativeProc].include?(converted_object['kind'])
      raise initializer_exception('TypeError', "wrong argument type #{core_class(converted)} (expected Proc)")
    end

    def initializer_exception_matches?(value, klass)
      return false unless value.is_a?(Hash) && value.key?('ref') && obj(value)['kind'] == 'GuestException'
      target = @classes.fetch(klass).fetch('id')
      current = @classes.fetch(obj(value).fetch('class'))
      loop do
        return true if current.fetch('id') == target
        parent = current['super']
        return false unless parent
        current = @classes.values.find { |entry| entry['id'] == parent }
        raise Unsupported, 'sealed exception ancestry is incomplete' unless current
      end
    end

    # mruby OP_APOST splits a positional vector into its middle (rest) Array
    # and trailing post arguments. Non-Arrays are treated as a one-value
    # vector, matching ary_new_from_regs in mruby's VM.
    def initializer_apost(source, pre, post)
      source_object=source.is_a?(Hash) && source.key?('ref') ? obj(source) : nil
      values=source_object && source_object['kind']=='Array' ? source_object.fetch('elements').dup : [source]
      if values.length > pre + post
        rest=values[pre,values.length-pre-post] || []
        suffix=post.zero? ? [] : values[-post,post]
      else
        rest=[]
        available=[values.length-pre,0].max
        suffix=values[pre,available] || []
        suffix=suffix.take(post)
        suffix += Array.new(post-suffix.length)
      end
      [allocate('Array','elements'=>rest),suffix]
    end

    def initializer_closure(frame, child, strict)
      closure_class_contract!
      parent_closure = frame[:closure] && obj(frame[:closure])
      if !parent_closure || parent_closure['strict']
        home = { 'env' => frame[:env], 'scope_irep' => frame[:id], 'scope_kind' => parent_closure ? 'lambda' : 'method' }
        guard = parent_closure && parent_closure['env']
      else
        home = parent_closure.fetch('return_home')
        guard = parent_closure['return_guard_env']
      end
      parent_ref=frame[:closure].is_a?(Hash) && frame[:closure]['ref']
      method_body=@execution_method_body_closures&.last
      method_body_ref=method_body.is_a?(Hash) && method_body['ref']
      parent_is_method_body=parent_ref && parent_ref==method_body_ref
      lexical_super_entry = !parent_is_method_body && parent_closure && parent_closure['defined_super_method_entry'] || @execution_method_entries&.last
      lexical_super_name = !parent_is_method_body && parent_closure && parent_closure['defined_super_method_name'] || @execution_method_names&.last
      allocate('Closure', 'irep' => child, 'self' => frame[:self], 'env' => frame[:env],
        'strict' => strict, 'orphan' => false, 'creation_kind' => 'block',
        'defined_super_method_entry' => lexical_super_entry,
        'defined_super_method_name' => lexical_super_name,
        'visibility_scope' => (@visibility_frames.last && ref(@visibility_frames.last.fetch('id'))),
        'return_home' => home, 'return_guard_env' => guard,
        'break_home' => { 'state' => 'unbound', 'scope_irep' => frame[:id] })
    end

    def initializer_proc_copy(value, strict:, orphan:, record:, instruction:)
      original = obj(value)
      raise Unsupported, 'Proc constructor requires a known Closure' unless original['kind'] == 'Closure'
      allocate('Closure', original.reject { |key, _| %w[id kind].include?(key) }.merge(
        'strict' => strict, 'orphan' => orphan, 'creation_kind' => 'proc',
        'constructor_chain' => original.fetch('constructor_chain', []) + [{'irep' => record[:id], 'pc' => instruction[:pc]}]))
    end

    def dispatch(receiver, name, arguments, record, ins, block: nil, keywords: [])
      return dispatch_legacy_initializer(receiver, name, arguments, record, ins) unless @closure_initialization || !keywords.empty?
      value = receiver.is_a?(Hash) && receiver.key?('ref') ? obj(receiver) : nil
      if %w[__method__ __callee__].include?(name) && arguments.empty? && keywords.empty?
        selector=@execution_method_names&.last || @execution_method_entries&.last&.split('#',2)&.last
        return selector ? intern_symbol(selector) : nil
      end
      if value && value['kind']=='Instance' && value['main'] && name=='include' && keywords.empty?
        core_arity!(arguments,1..)
        entry=@classes.fetch('Object')
        core_mutable!(entry)
        arguments.reverse_each do |argument|
          included=core_object(argument)
          core_error('TypeError','wrong argument type (expected Module)') unless included && included['kind']=='ClassRef' && @classes.dig(included['name'],'module')
          module_name=included['name']
          core_error('ArgumentError','cyclic include detected') if definition_ancestors(module_name).include?('Object')
          (entry['includes'] ||= []).unshift(module_name) unless definition_ancestors('Object').include?(module_name)
          hook_owner=@classes.dig(module_name,'singleton_class')
          definition_invoke_hook(hook_owner,'included',argument,[class_value('Object')]) if hook_owner && lookup_instance_method(hook_owner,'included')
        end
        return receiver
      end
      if name=='catch' && keywords.empty?
        core_arity!(arguments,0..1)
        core_error('ArgumentError','block required') unless block
        tag=arguments.empty? ? allocate('Instance','class'=>'Object','ivars'=>{}) : arguments[0]
        (@initializer_catch_tags ||= []) << tag
        begin
          return dispatch(block,'call',[tag],record,ins)
        rescue GuestControl=>control
          raise unless control.kind=='THROW' && initializer_catch_tag_same?(tag,control.target)
          return control.value
        ensure
          @initializer_catch_tags.pop
        end
      end
      if name=='throw' && keywords.empty?
        core_arity!(arguments,1..2)
        tag=arguments[0];value=arguments.length>1 ? arguments[1] : nil
        unless (@initializer_catch_tags || []).any?{|active|initializer_catch_tag_same?(active,tag)}
          text=tag.is_a?(Hash) && tag.key?('symbol') ? @intern_symbols[tag['symbol']].to_s : core_class(tag)
          error=initializer_exception('UncaughtThrowError',"uncaught throw #{text}")
          obj(error.value)['tag']=tag;obj(error.value)['value']=value
          raise error
        end
        raise GuestControl.new('THROW',value,tag)
      end
      if value && value['kind'] == 'Closure' && name == 'call'
        if (composed=value['composed'])
          first,second=composed.values_at('first','second')
          inner,outer=composed['direction']=='left' ? [second,first] : [first,second]
          intermediate=dispatch(inner,'call',arguments,record,ins,block:block,keywords:keywords)
          return dispatch(outer,'call',[intermediate],record,ins)
        end
        return execute(value.fetch('irep'), value.fetch('self'), arguments, closure: receiver, block: block, keywords: keywords)
      end
      if value && value['kind'] == 'ClassRef' && value['name'] == 'Proc' && name == 'new'
        unsupported(record, ins, 'Proc.new accepts no positional args or keywords') unless arguments.empty? && keywords.empty?
        source_block=block || @initializer_frames.last&.[](:block)
        raise initializer_exception('ArgumentError','tried to create Proc object without a block') unless source_block
        return initializer_proc_copy(source_block, strict: obj(source_block).fetch('strict'), orphan: !obj(source_block).fetch('strict'), record: record, instruction: ins)
      end
      if %w[proc lambda].include?(name) && @methods["App##{name}"].nil?
        unsupported(record, ins, 'proc/lambda accepts no positional args or keywords') unless arguments.empty? && keywords.empty?
        source_block=block || @initializer_frames.last&.[](:block)
        raise initializer_exception('ArgumentError','tried to create Proc object without a block') unless source_block
        return source_block if name == 'lambda' && obj(source_block).fetch('strict')
        return initializer_proc_copy(source_block, strict: name == 'lambda', orphan: name == 'proc', record: record, instruction: ins)
      end
      if name == 'raise' && !@methods.key?('App#raise')
        unsupported(record, ins, 'guest raise requires one String') unless keywords.empty? && arguments.length == 1 && obj(arguments[0])['kind'] == 'String'
        raise initializer_exception('RuntimeError', [obj(arguments[0]).fetch('bytes')].pack('H*'))
      end
      if value && value['kind'] == 'Instance'
        owner=value['class'];seen={};id=nil;method_body=nil
        while owner && !seen[owner]
          seen[owner]=true
          key=owner+'#'+name
          if @methods.key?(key)
            id=@methods[key]
            method_body=@method_closures && @method_closures[key]
            break
          end
          parent=@classes.dig(owner,'super')
          owner=@classes.find{|_,entry|entry['id']==parent}&.first
        end
        return execute(id, receiver, arguments, block: block, keywords: keywords, closure: method_body) if id
      end
      if value && value['kind'] == 'GuestException' && name == 'message' && arguments.empty? && keywords.empty?
        return value.fetch('message')
      end
      if value && value['kind']=='GuestException' && %w[tag value].include?(name) && arguments.empty? && keywords.empty?
        return value[name]
      end
      if value && value['kind'] == 'GuestException' && name == 'initialize'
        core_arity!(arguments,0..1)
        core_mutable!(value)
        message = arguments.empty? || arguments[0].nil? ? core_string(value.fetch('class')) : arguments[0]
        message_object = obj(message)
        message = core_send(message, 'to_s') unless message_object && message_object['kind'] == 'String'
        value['message'] = message
        value['explicit_message'] = !arguments.empty? && !arguments[0].nil?
        return receiver
      end
      unsupported(record, ins, 'keywords require a known guest method or constructor') unless keywords.empty?
      dispatch_legacy_initializer(receiver, name, arguments, record, ins)
    end

    def execute_closure_initializer(id, self_value, arguments, closure:, block:, keywords: [])
      record = @rite.records.fetch(id)
      @initializer_frames ||= []
      @initializer_scope_counter = (@initializer_scope_counter || 0) + 1
      parent = closure && obj(closure)['env']
      frame = { id: id, self: self_value, closure: closure, block: block,
                scope: @initializer_scope_counter, env: initializer_env(id, parent) }
      if @execution_ids && @execution_ids.last==id && @execution_receivers && @execution_receivers.last==self_value
        frame[:method_entry_key]=@execution_method_entries.last if @execution_method_entries && @execution_method_entries.last
      end
      @initializer_backref_owners ||= {}
      env_id=frame[:env]['ref']
      frame[:backref_owner]=parent ? (@initializer_backref_owners[parent['ref']] || parent['ref']) : env_id
      @initializer_backref_owners[env_id]=frame[:backref_owner]
      @initializer_frames << frame
      if block && obj(block)['creation_kind'] == 'block' && obj(block).dig('break_home', 'state') == 'unbound'
        obj(block)['break_home'] = { 'state' => 'active', 'scope' => frame[:scope], 'scope_irep' => id }
      end
      registers = Array.new(record[:nregs])
      get = ->(index) { (cell = initializer_env_cell(frame[:env], index)) ? obj(cell)['value'] : registers[index] }
      set = ->(index, value) { (cell = initializer_env_cell(frame[:env], index)) ? obj(cell)['value'] = value : registers[index] = value }
      set.call(0, self_value)
      instructions = record.fetch(:instructions)
      pc_to_index = instructions.each_with_index.to_h { |ins, index| [ins[:pc], index] }
      index = 0
      pending = nil
      handled = []
      steps = 0
      previous_pc = nil
      while index < instructions.length
        ins = instructions[index]
        frame[:pc] = ins[:pc]
        # A catch entry is suppressed only while its current unwind is in
        # progress. A loop may enter the same protected range again.
        handled.reject! do |handler|
          handler[:begin] <= ins[:pc] && ins[:pc] < handler[:end] &&
            (!previous_pc || previous_pc < handler[:begin] || previous_pc >= handler[:end])
        end
        op = ins[:op]
        a, b, c = ins[:args]
        next_pc = instructions[index + 1]&.fetch(:pc) || record[:ilen]
        next_index = index + 1
        begin
          case op
          when 'NOP', 'DEBUG' then nil
          when 'ENTER'
            if !keywords.empty?
              parameter_spec=ClosureValues::PositionalEntry.decode(a)
              accepts_positional=(parameter_spec[:required]+parameter_spec[:optional]+parameter_spec[:post]>0 || parameter_spec[:rest]>0)
              if !parameter_spec[:keywords].positive? && parameter_spec[:keyword_rest].zero? && accepts_positional
                entries=[]
                keywords.each do |key,value|
                  index=entries.index{|pair|pair[0]==key}
                  index ? entries[index]=[key,value] : entries<<[key,value]
                end
                kw_hash=allocate('Hash','entries'=>entries)
                obj(kw_hash)['ruby2_keywords_hash']=true if (@execution_method_ruby2_keywords || []).last || @irep_ruby2_keywords.fetch(record[:id],false)
                arguments=arguments+[kw_hash]
                keywords=[]
              end
            end
            bound = AppKeywordEntry.bind(a, arguments, keywords: keywords, strict: !closure || obj(closure).fetch('strict') || record[:curried_proc],
              array_elements: ->(v) { v.is_a?(Hash) && v.key?('ref') && obj(v)['kind'] == 'Array' ? obj(v).fetch('elements') : nil },
              make_array: ->(values) { allocate('Array', 'elements' => values) })
            raise initializer_exception(bound[:error][:class], bound[:error][:message]) if bound[:error]
            raise initializer_exception('ArgumentError', 'no block accepted') if bound[:spec][:no_block] == 1 && block
            bound[:values].each_with_index { |v, slot| set.call(slot + 1, v) }
            frame[:keyword_plan] = bound
            if bound[:keyword_slot]
              frame[:keyword_hash] = allocate('Hash', 'entries' => bound[:keyword_entries])
              set.call(bound[:keyword_slot], frame[:keyword_hash])
            elsif !keywords.empty?
              core_error('ArgumentError','no keywords accepted')
            end
            set.call(bound[:block_slot], block)
            next_index += bound[:optional_supplied]
          when 'KEY_P'
            unsupported(record, ins, 'KEY_P requires keyword ENTER') unless frame[:keyword_hash]
            set.call(a, AppKeywordEntry.key_present(frame.fetch(:keyword_plan), intern_symbol(symbol(record, b))))
          when 'KARG'
            unsupported(record, ins, 'KARG requires keyword ENTER') unless frame[:keyword_hash]
            result = AppKeywordEntry.take_keyword(frame.fetch(:keyword_plan), intern_symbol(symbol(record, b)), key_name: ->(_key) { symbol(record, b) })
            raise initializer_exception(result[:error][:class], result[:error][:message]) if result[:error]
            frame[:keyword_plan] = result[:plan]
            obj(frame[:keyword_hash])['entries'] = result[:plan][:keyword_entries]
            obj(frame[:keyword_hash]).delete('key_hashes')
            set.call(a, result[:value])
          when 'KEYEND'
            unsupported(record, ins, 'KEYEND requires keyword ENTER') unless frame[:keyword_hash]
            result = AppKeywordEntry.end_keywords(frame.fetch(:keyword_plan), key_name: ->(key) do
              if key.is_a?(Hash) && key.key?('symbol')
                @intern_symbols.key(key.fetch('symbol')) || 'unknown'
              elsif (object=core_object(key)) && object['kind']=='String'
                '"'+[object.fetch('bytes')].pack('H*')+'"'
              else
                core_class(key)
              end
            end)
            raise initializer_exception(result[:error][:class], result[:error][:message]) if result[:error]
          when 'MOVE' then set.call(a, get.call(b))
          when 'LOADSELF' then set.call(a, self_value)
          when 'LOADNIL' then set.call(a, nil)
          when 'LOADTRUE' then set.call(a, true)
          when 'LOADFALSE' then set.call(a, false)
          when 'LOADI__1' then set.call(a, -1)
          when /\ALOADI_([0-7])\z/ then set.call(a, Regexp.last_match(1).to_i)
          when 'LOADI8' then set.call(a, b)
          when 'LOADINEG' then set.call(a, -b)
          when 'LOADI16' then set.call(a, b >= 32_768 ? b - 65_536 : b)
          when 'LOADI32' then number = b << 16 | c; set.call(a, number >= 2**31 ? number - 2**32 : number)
          when 'LOADL'
            literal=record[:pool].fetch(b);set.call(a,literal.key?(:float) ? allocate('Float','bits'=>literal[:float_bits]) : literal.fetch(:integer))
          when 'LOADSYM' then set.call(a, intern_symbol(symbol(record,b)))
          when 'SYMBOL' then set.call(a,intern_symbol([record[:pool].fetch(b).fetch(:bytes)].pack('H*').force_encoding(Encoding::UTF_8)))
          when 'INTERN'
            source=core_object(get.call(a))
            core_error('TypeError','String required for Symbol conversion') unless source && source['kind']=='String'
            set.call(a,intern_symbol([source.fetch('bytes')].pack('H*').force_encoding(Encoding::UTF_8)))
          when 'STRING' then set.call(a, literal(record, b))
          when 'ARRAY' then set.call(a, allocate('Array', 'elements' => b.times.map { |offset| get.call(a + offset) }))
          when 'RANGE_INC','RANGE_EXC' then set.call(a,allocate('Range','begin'=>get.call(a),'end'=>get.call(a+1),'exclude_end'=>op=='RANGE_EXC','frozen'=>true))
          when 'APOST'
            rest,suffix=initializer_apost(get.call(a),b,c)
            set.call(a,rest)
            suffix.each_with_index{|value,offset|set.call(a+offset+1,value)}
          when 'ARYSPLAT'
            value=get.call(a)
            converted=value.nil? ? nil : core_try_conversion(value,'to_a','Array')
            elements=value.nil? ? [] : (converted ? obj(converted).fetch('elements').dup : [value])
            set.call(a,allocate('Array','elements'=>elements))
          when 'ARYCAT'
            set.call(a,allocate('Array','elements'=>[])) if get.call(a).nil?
            value=get.call(a+1)
            converted=value.nil? ? nil : core_try_conversion(value,'to_a','Array')
            elements=value.nil? ? [] : (converted ? obj(converted).fetch('elements') : [value])
            obj(get.call(a)).fetch('elements').concat(elements)
          when 'ARRAY2' then set.call(a, allocate('Array', 'elements' => c.times.map { |offset| get.call(b + offset) }))
          when 'HASH' then set.call(a, allocate('Hash', 'entries' => b.times.map { |offset| [insertion_hash_key(get.call(a + offset * 2)), get.call(a + offset * 2 + 1)] }))
          when 'HASHADD'
            target=core_hash!(get.call(a))
            b.times{|offset|core_hash_set(target,get.call(a+1+offset*2),get.call(a+2+offset*2))}
          when 'HASHCAT'
            target=core_hash!(get.call(a));other=get.call(a+1)
            other=core_send(other,'to_hash') unless core_object(other)&.[]('kind')=='Hash'
            core_hash!(other)['entries'].each{|key,value|core_hash_set(target,key,value)}
          when 'ARYPUSH'
            target=obj(get.call(a));core_mutable!(target)
            target.fetch('elements').concat(b.times.map{|offset|get.call(a+offset+1)})

          when 'GETIV' then set.call(a, definition_ivars(self_value).fetch(symbol(record,b),nil))
          when 'SETIV'
            unsupported(record,ins,'write to frozen Instance') if obj(self_value)['frozen']
            definition_write_ivar(self_value,symbol(record,b),get.call(a))
          when 'GETGV', 'GETSV'
            global_name=symbol(record,b)
            backref_handled,backref_value=initializer_backref_special(frame,global_name)
            set.call(a,backref_handled ? backref_value : @global_variables[global_name])
          when 'SETGV' then @global_variables[symbol(record,b)]=get.call(a)
          when 'GETCV' then set.call(a,definition_class_variable(symbol(record,b)))
          when 'SETCV' then definition_class_variable(symbol(record,b),get.call(a),write:true)
          when 'MODULE' then set.call(a,definition_module(symbol(record,b),get.call(a)))
          when 'SCLASS' then set.call(a,class_value(definition_singleton(get.call(a))))
          when 'SDEF'
            owner=definition_singleton(get.call(a));child=record[:children].fetch(c)
            register_guest_method(owner,symbol(record,b),child)
            @record_owners[child]=definition_variable_owner
            # SDEF changes the method-dispatch owner, not the lexical constant
            # nesting. Keep the real enclosing source scopes for its body.
            @record_nesting[child]=@record_nesting.fetch(@execution_ids.last,[]).dup
            set.call(a,intern_symbol(symbol(record,b)))

          when 'ALIAS' then definition_alias(definition_owner,symbol(record,a),symbol(record,b))
          when 'UNDEF' then definition_undef(definition_owner,symbol(record,a))
          when 'OCLASS' then set.call(a, class_value('Object'))
        when 'CLASS' then set.call(a,definition_class(symbol(record,b),get.call(a),get.call(a+1)))
        when 'EXEC'
          child=record[:children].fetch(b)
          set.call(a,definition_execute_class(child,get.call(a)))
        when 'TCLASS' then set.call(a,class_value(definition_owner))
        when 'METHOD'
          set.call(a, allocate('MethodRef', 'irep' => record[:children].fetch(b)))
        when 'DEF'
          owner = obj(get.call(a)).fetch('name')
          method = obj(get.call(a + 1))
          unsupported(record, ins, 'DEF needs METHOD') unless method['kind'] == 'MethodRef'
          register_guest_method(owner, symbol(record, b), method.fetch('irep'))
          set.call(a, intern_symbol(symbol(record, b)))
        when 'TDEF'
          owner = definition_owner
          register_guest_method(owner, symbol(record, b), record[:children].fetch(c))
          set.call(a, intern_symbol(symbol(record, b)))
          when 'SETCONST' then capture_scalar_constant(record, ins, symbol(record,b), get.call(a))
          when 'GETMCNST'
            owner=obj(get.call(a)).fetch('name');name=symbol(record,b)
            found,value,resolved=definition_constant_lookup_details(owner,name)
            if found && @classes[resolved].fetch('private_constants',[]).include?(name)
              core_error('NameError',"private constant #{definition_class_module_text(resolved)}::#{name} referenced")
            end
            set.call(a,found ? value : definition_const_missing(class_value(owner),owner,name))
          when 'SETMCNST'
            owner=obj(get.call(a+1)).fetch('name')
            definition_constant_set(owner,symbol(record,b),get.call(a))
          when 'GETCONST'
            closure_class_contract! if symbol(record, b) == 'Proc'
            name = symbol(record, b)
            set.call(a, captured_guest_constant(record, ins, name))
          when 'BLOCK', 'LAMBDA' then set.call(a, initializer_closure(frame, record[:children].fetch(b), ins.key?(:proc_api_strict) ? ins[:proc_api_strict] : op == 'LAMBDA'))
          when 'PROCCOPY' then set.call(a,allocate('Closure',obj(closure).reject{|key,_|%w[id kind].include?(key)}))
          when 'PROCCURRYLIMIT'
            extra=obj(get.call(a)).fetch('elements').length
            raise initializer_exception('ArgumentError',"wrong number of arguments (given #{ins[:curry_total]+extra}, expected #{ins[:curry_total]})") if ins[:curry_strict] && extra>0
          when 'GETUPVAR'
            cell = initializer_upvar(frame, record, ins)
            set.call(a, cell ? obj(cell).fetch('value') : nil)
          when 'SETUPVAR'
            cell = initializer_upvar(frame, record, ins)
            obj(cell)['value'] = get.call(a) if cell
          when 'GETIDX', 'GETIDX0'
            operands = ClosureValues.index_read_operands(op, ins[:args])
            key = operands.key?(:key_constant) ? operands.fetch(:key_constant) : get.call(operands.fetch(:key_register))
            result=core_index_read(get.call(operands.fetch(:receiver)),key)
            set.call(a, result)
          when 'AREF'
            source=get.call(b);array=core_object(source)
            set.call(a,array && array['kind']=='Array' ? array['elements'][c] : c==0 ? source : nil)
          when 'APOST'
            rest,suffix=initializer_apost(get.call(a),b,c)
            set.call(a,rest)
            suffix.each_with_index{|value,offset|set.call(a+offset+1,value)}
          when 'SETIDX'
            set.call(a,core_index_write(get.call(a),get.call(a+1),get.call(a+2)))
          when 'ADD', 'STRCAT'
            left, right = get.call(a), get.call(a + 1)
            right=dispatch(right,'to_s',[],record,ins) if op=='STRCAT' && !(right.is_a?(Hash) && right.key?('ref') && obj(right)['kind']=='String')
            if op == 'ADD' && left.is_a?(Integer) && right.is_a?(Integer)
              set.call(a, left + right)
            elsif core_object(left)&.[]('kind') == 'String' && core_object(right)&.[]('kind') == 'String'
              set.call(a, string_core_value(string_core_host(left)+string_core_host(right)))
            elsif op=='ADD' && left.is_a?(Integer) && core_object(right)&.[]('kind')=='Instance'
              set.call(a,core_integer_coerce_operation(left,'+',right))
            else set.call(a,dispatch(left,'+',[right],record,ins))
            end
          when 'SUB','MUL','DIV'
            left,right=get.call(a),get.call(a+1);name={'SUB'=>'-','MUL'=>'*','DIV'=>'/'}.fetch(op)
            core_error('ZeroDivisionError','divided by 0') if op == 'DIV' && left.is_a?(Integer) && right == 0
            if left.is_a?(Integer) && !right.is_a?(Integer) && core_object(right)&.[]('kind')=='Instance'
              set.call(a,core_integer_coerce_operation(left,name,right))
            else
              set.call(a,left.is_a?(Integer) && right.is_a?(Integer) ? left.public_send(name,right) : dispatch(left,name,[right],record,ins))
            end
          when 'ADDI','SUBI','ADDILV','SUBILV'
            increment=op.end_with?('ILV') ? c : b
            value=get.call(a);name=op.start_with?('SUB') ? '-' : '+'
            set.call(a,value.is_a?(Integer) ? value.public_send(name,increment) : dispatch(value,name,[increment],record,ins))
          when 'EQ' then set.call(a, guest_equal?(get.call(a), get.call(a + 1)))
          when 'LT','LE','GT','GE'
            left,right=get.call(a),get.call(a+1);name={'LT'=>'<','LE'=>'<=','GT'=>'>','GE'=>'>='}.fetch(op)
            set.call(a,left.is_a?(Integer) && right.is_a?(Integer) ? left.public_send(name,right) : dispatch(left,name,[right],record,ins))
          when 'SSEND', 'SSEND0', 'SSENDB', 'SEND', 'SEND0', 'SENDB'
            call = AppKeywordEntry.decode_call(%w[SSEND0 SEND0].include?(op) ? 0 : c)
            count,keyword_count=call.values_at(:positional_count,:keyword_count)
            positional_slots=call[:packed_positional] ? 1 : count
            argv=call[:packed_positional] ? obj(get.call(a+1)).fetch('elements').dup : count.times.map{|offset|get.call(a+1+offset)}
            argv.concat(obj(get.call(ins[:curry_rest_register])).fetch('elements')) if ins[:curry_rest_register]
            receiver=op.start_with?('SSEND') ? self_value : get.call(a)
            keyword_slots=call[:packed_keywords] ? 1 : keyword_count*2
            pairs=call[:packed_keywords] ? obj(get.call(a+positional_slots+1)).fetch('entries').map(&:dup) : keyword_count.times.map{|offset|[get.call(a+positional_slots+1+offset*2),get.call(a+positional_slots+2+offset*2)]}
            if call[:packed_positional] && (hash=core_object(argv.last)) && hash['kind']=='Hash' && hash['ruby2_keywords_hash']
              argv.pop
              pairs.concat(hash.fetch('entries').map(&:dup))
            end
            native_hash_class=receiver.is_a?(Hash) && receiver.key?('ref') && obj(receiver)['kind']=='ClassRef' && (obj(receiver)['name']=='Hash' || @classes.dig(obj(receiver)['name'],'super')==@classes['Hash']['id'])
            passed_block=op.end_with?('B') ? get.call(a+positional_slots+keyword_slots+1) : nil
            passed_block=initializer_block_to_proc(passed_block,record,ins)
            set.call(a,dispatch(receiver,symbol(record,b),argv,record,ins,block:passed_block,keywords:pairs))
          when 'ARGARY'
            first=(b>>11)&63;rest=(b>>10)&1;post=(b>>5)&31;keys=(b>>4)&1;level=b&15
            unsupported(record,ins,'outer-scope ARGARY needs lexical argument cells') unless level==0
            values=first.times.map{|offset|get.call(offset+1)}
            values.concat(obj(get.call(first+1)).fetch('elements')) if rest==1
            values.concat(post.times.map{|offset|get.call(first+rest+offset+1)})
            if (b&(1<<30))!=0
              values=arguments.dup
            end
            trailing_one=get.call(first+rest+post+1)
            trailing_two=get.call(first+rest+post+2) if keys==1
            if (b&(1<<30))!=0
              keys==1 ? trailing_two=block : trailing_one=block
            end
            set.call(a,allocate('Array','elements'=>values))
            set.call(a+1,trailing_one)
            set.call(a+2,trailing_two) if keys==1
          when 'SUPER'
            call=AppKeywordEntry.decode_call(b);count=call[:positional_count];keyword_count=call[:keyword_count]
            positional_slots=call[:packed_positional] ? 1 : count
            argv=call[:packed_positional] ? obj(get.call(a+1)).fetch('elements').dup : count.times.map{|offset|get.call(a+1+offset)}
            keyword_slots=call[:packed_keywords] ? 1 : keyword_count*2
            pairs=call[:packed_keywords] ? obj(get.call(a+positional_slots+1)).fetch('entries').map(&:dup) : keyword_count.times.map{|offset|[get.call(a+positional_slots+1+offset*2),get.call(a+positional_slots+2+offset*2)]}
            if call[:packed_positional] && (hash=core_object(argv.last)) && hash['kind']=='Hash' && hash['ruby2_keywords_hash']
              argv.pop
              pairs.concat(hash.fetch('entries').map(&:dup))
            end
            passed_block=get.call(a+positional_slots+keyword_slots+1)
            passed_block=initializer_block_to_proc(passed_block,record,ins)
            set.call(a,definition_super(record,self_value,argv,block:passed_block,keywords:pairs))
          when 'BLKPUSH'
            level=b&15
            if level==0
              accepted=frame[:block]
            else
              slot=1+((b>>11)&63)+((b>>10)&1)+((b>>5)&31)+((b>>4)&1)
              cell=initializer_upvar(frame,record,{args:[a,slot,level-1]})
              accepted=cell && obj(cell)['value']
            end
            raise initializer_exception('LocalJumpError','unexpected yield') unless accepted
            set.call(a,accepted)
          when 'BLKCALL'
            value = get.call(a)
            unless value && value.is_a?(Hash) && value.key?('ref') && %w[Closure NativeProc].include?(obj(value)['kind'])
              raise initializer_exception('LocalJumpError', 'no block given (yield)')
            end
            set.call(a, dispatch(value, 'call', b.times.map { |offset| get.call(a + offset + 1) }, record, ins))
          when 'JMP', 'JMPIF', 'JMPNOT', 'JMPNIL', 'JMPUW'
            jump = %w[JMP JMPUW].include?(op) || (op=='JMPNIL' ? get.call(a).nil? : (op == 'JMPIF' ? ![nil, false].include?(get.call(a)) : [nil, false].include?(get.call(a))))
            if jump
              offset = ins[:args].last; offset -= 65_536 if offset >= 32_768
              target_pc = ins[:aot_jump_target] || next_pc + offset
              if op == 'JMPUW'
                raise GuestControl.new('JUMP', nil, target_pc)
              end
              next_index = pc_to_index.fetch(target_pc)
            end
          when 'EXCEPT'
            set.call(a, pending.is_a?(GuestRaised) ? pending.value : pending)
            pending = nil
          when 'RESCUE'
            value, klass = get.call(a), obj(get.call(b)).fetch('name')
            set.call(b, initializer_exception_matches?(value, klass))
          when 'RAISEIF'
            value = get.call(a)
            if value.is_a?(GuestControl)
              raise value
            elsif value
              exception = value.is_a?(Hash) && value.key?('ref') && obj(value)
              unsupported(record, ins, 'RAISEIF requires a pending guest exception') unless exception && exception['kind'] == 'GuestException'
              message = [obj(exception.fetch('message')).fetch('bytes')].pack('H*')
              raise GuestRaised.new(value, exception.fetch('class'), message)
            end
          when 'MATCHERR'
            unless get.call(a) && get.call(a) != false
              raise initializer_exception('NoMatchingPatternError', 'pattern not matched')
            end
          when 'RETURN_BLK', 'BREAK'
            value = get.call(a)
            raise GuestControl.new('NORMAL',value,frame[:scope]) if op=='RETURN_BLK' && !closure
            if closure && obj(closure).fetch('strict')
              raise GuestControl.new('NORMAL', value, frame[:scope])
            end
            data = closure && obj(closure)
            if op == 'RETURN_BLK'
              home = data && data['return_home']; guard = data && data['return_guard_env']
              owner = home && @initializer_frames.find { |entry| entry[:env] == home['env'] }
              valid_guard = !guard || !obj(guard).fetch('closed')
              raise initializer_exception('LocalJumpError', 'unexpected return') unless owner && valid_guard
              raise GuestControl.new('RETURN_TO', value, owner[:scope])
            end
            home = data && data['break_home']
            owner = home && home['state'] == 'active' && @initializer_frames.find { |entry| entry[:scope] == home['scope'] }
            raise initializer_exception('LocalJumpError', 'break from proc-closure') unless owner && !data.fetch('orphan')
            raise GuestControl.new('BREAK_TO', value, owner[:scope])
          when 'RETURN' then raise GuestControl.new('NORMAL', get.call(a), frame[:scope])
          when 'RETSELF' then raise GuestControl.new('NORMAL', self_value, frame[:scope])
          when 'RETTRUE' then raise GuestControl.new('NORMAL', true, frame[:scope])
          when 'RETFALSE' then raise GuestControl.new('NORMAL', false, frame[:scope])
          when 'RETNIL', 'STOP' then raise GuestControl.new('NORMAL', nil, frame[:scope])
          else unsupported(record, ins)
          end
        rescue GuestRaised, GuestControl => control
          handlers = record.fetch(:catch_handlers).select do |handler|
            handler[:begin] <= ins[:pc] && ins[:pc] < handler[:end] &&
              !handled.include?(handler) && (handler[:type] == 1 || control.is_a?(GuestRaised))
          end
          if control.is_a?(GuestControl) && control.kind == 'JUMP'
            handlers.reject! { |handler| handler[:target] == control.target || (handler[:begin] <= control.target && control.target < handler[:end]) }
          end
          # mruby catch entries are ordered outer-to-inner. Handle the
          # innermost rescue before an enclosing ensure.
          handler = handlers.last
          if handler
            pending = control; handled << handler
            next_index = pc_to_index.fetch(handler[:target])
          elsif control.is_a?(GuestControl) && control.kind == 'JUMP'
            pending = nil; next_index = pc_to_index.fetch(control.target)
          elsif control.is_a?(GuestControl) && control.target == frame[:scope]
            return control.value
          else
            raise control
          end
        end
        previous_pc = ins[:pc]
        index = next_index
        steps += 1
        unsupported(record, ins, 'initialization execution step limit') if steps > 100_000
      end
      nil
    rescue GuestRaised
      @last_guest_failure_frames ||= (@initializer_frames || []).map do |active|
        { 'irep'=>active[:id], 'pc'=>active[:pc], 'selector'=>active[:selector] }
      end
      raise
    ensure
      if frame
        obj(frame[:env])['closed'] = true
        @initializer_frames.pop
      end
    end

    def snapshot
      request_closures = ClosureValues.request_closure_constructor?(@rite.records, @methods, root_class:@heap.fetch(@root_app_id).fetch('class'),classes:@classes,objects:@heap,root_object:@heap.fetch(@root_app_id))
      return snapshot_legacy_initializer unless @closure_initialization || request_closures
      closure_class_contract!
      live = {}
      visit = nil
      edge = ->(value) { visit.call(value.fetch('ref')) if value.is_a?(Hash) && value.key?('ref') }
      visit = lambda do |id|
        next if live[id]
        original = @heap.fetch(id)
        value = Marshal.load(Marshal.dump(original))
        live[id] = value
        case value['kind']
        when 'Instance' then value.fetch('ivars').each_value(&edge)
        when 'Array' then value.fetch('elements').each(&edge)
        when 'Hash' then value.fetch('entries').flatten(1).each(&edge)
        when 'Cell' then edge.call(value.fetch('value'))
        when 'Env'
          raise Unsupported, 'snapshot contains an active lexical Env' unless value.fetch('closed')
          edge.call(value['parent']); value.fetch('cells').each { |_, cell| edge.call(cell) }
        when 'Closure'
          edge.call(value.fetch('self')); edge.call(value.fetch('env')); edge.call(value['return_guard_env']); edge.call(value['visibility_scope'])
          edge.call(value.fetch('return_home').fetch('env'))
          value['return_home']['state'] = 'inactive'
          value['break_home'].delete('scope'); value['break_home']['state'] = 'inactive'
        when 'GuestException' then %w[message name args backtrace].each{|field|edge.call(value[field])}
        when 'NativeProc' then edge.call(value['receiver'])
        when 'Enumerator'
          edge.call(value['receiver']);value.fetch('arguments').each(&edge);edge.call(value['arguments_array'])
          edge.call(value['sequence']);edge.call(value['peek_values'])
        when 'VisibilityScope' then edge.call(value['self'])
        when 'String','Float','ClassRef' then nil
        else raise Unsupported, "unsupported Closure graph kind #{value['kind']}"
        end
      end
      visit.call(@root_app_id)
      data = snapshot_legacy_initializer
      return data unless request_closures || live.values.any? { |value| value['kind'] == 'Closure' }
      data.merge('schema_version' => ClosureValues::SCHEMA_VERSION,
        'closure_codec' => ClosureValues::VERSION,
        'closure_contract' => ClosureValues.manifest(class_ids: ClosureValues::CLASS_IDS.to_h { |name, _| [name, @classes.fetch(name).fetch('id')] }),
        'objects' => live.values.sort_by { |value| value.fetch('id') })
    end
  end
end
