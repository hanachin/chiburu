# frozen_string_literal: true
require_relative 'core_operations'
module ChiburuPrototype
  module GuestCoreOperations
    def allocate(kind,fields)
      if kind=='Instance' && @classes.key?(fields['class']) && definition_native_ancestor?(fields['class'],'Mutex')
        return super('Mutex',fields.merge('locked'=>false,'ivars'=>{}))
      end
      if kind=='Instance' && @classes.key?(fields['class']) && definition_native_ancestor?(fields['class'],'Array')
        return super('Array',fields.merge('elements'=>[]))
      end
      if kind=='Instance' && @classes.key?(fields['class']) && definition_native_ancestor?(fields['class'],'Range')
        return super('Range',fields.merge('begin'=>nil,'end'=>nil,'exclude_end'=>false,'range_initialized'=>false))
      end
      fields=fields.merge('range_initialized'=>true) if kind=='Range' && !fields.key?('range_initialized')
      super(kind,fields)
    end
    def dispatch(receiver,name,args,record,ins,block:nil,keywords:[])
      # Initialization-time File handles are the only filesystem objects kept
      # outside the guest heap.  The handle table is keyed by guest object id,
      # so serializing the ordinary guest graph never serializes a CRuby IO.
      object=core_object(receiver)
      owner=object && object['kind']=='ClassRef' ? object['name'] : core_class(receiver)
      if object && object['kind']=='ClassRef' && owner=='Random' && name=='urandom' &&
          @classes.dig('Random','random_core')=='capture-urandom-v1' && !guest_random_method_override?(object,name)
        return guest_random_urandom(receiver,args,record,ins,block,keywords)
      end
      if owner=='Random' && @classes.dig('Random','random_core')=='capture-urandom-v1' &&
          %w[new rand bytes seed srand].include?(name) && !guest_random_method_override?(object,name)
        core_error('NotImplementedError','Random generation APIs other than initialization Random.urandom are not supported')
      end
      if @source_loader_roots && guest_file_api?(object,owner,name)
        return guest_file_dispatch(receiver,object,owner,name,args,record,ins,block,keywords)
      end
      operation=ins && ins[:core_operation]
      unless operation
        object=core_object(receiver)
        if object && object['kind']=='Instance' && object['class']=='Monitor' &&
            %w[initialize enter exit try_enter synchronize mon_locked? mon_owned? mon_check_owner wait_for_cond mon_enter mon_exit mon_try_enter mon_synchronize try_mon_enter].include?(name) &&
            !lookup_instance_method('Monitor',name)
          return monitor_native_dispatch(receiver,object,name,args,record,ins,block,keywords)
        end
        return super
      end
      kind,selector,argc=CoreOperations::CATALOG.fetch(operation)
      return super unless name==selector
      previous_context=@core_hash_context
      @core_hash_context=[record,ins.reject{|key,_|key==:core_operation}]
      begin
      core_arity!(args,argc)
      core_error('ArgumentError','internal operation has no keyword/block channel') unless keywords.empty? && !block
      object=core_object(receiver)
      if kind=='Mutex'
        core_error('TypeError','Mutex storage required') unless object && object['kind']=='Mutex'
        core_error('ArgumentError','internal operation has no keyword/block channel') unless keywords.empty? && !block
        if selector=='__mutex_validate_yield'
          core_error('LocalJumpError','no block given') unless definition_block_given?
          return nil
        end
        locked=object.fetch('locked',false)
        case selector
        when 'locked?','owned?' then return locked
        when 'try_lock'
          return false if locked
          object['locked']=true
          return true
        when 'lock'
          core_error('ThreadError','deadlock; recursive locking') if locked
          object['locked']=true
          return receiver
        when 'unlock'
          core_error('ThreadError','Attempt to unlock a mutex which is not locked') unless locked
          object['locked']=false
          return receiver
        end
      end
      core_error('TypeError',"#{kind} storage required") unless kind=='Object' || object && object['kind']==kind
      case kind
      when 'Array'
        items=object.fetch('elements')
        case selector
        when 'length' then items.length
        when '[]'
          core_error('TypeError','Integer index required') unless args[0].is_a?(Integer)
          items[args[0]]
        when '[]='
          core_mutable!(object);core_error('TypeError','Integer index required') unless args[0].is_a?(Integer)
          core_error('IndexError','index too small') if args[0]<-items.length
          items[args[0]]=args[1]
        when '<<' then core_mutable!(object);items << args[0];receiver
        when 'replace'
          core_mutable!(object);source=core_object(args[0])
          core_error('TypeError','Array required') unless source && source['kind']=='Array'
          items.replace(source.fetch('elements'));receiver
        when 'join'
          separator=string_core_host(args[0])
          string_core_value(collection_join_text(receiver,separator,[]))
        end
      when 'Hash' then core_hash_dispatch(receiver,selector,args,nil)
      when 'Range'
        if selector=='__range_initialize'
          core_error('NameError','already initialized range') if object['range_initialized']
          core_mutable!(object)
          object.merge!('begin'=>args[0],'end'=>args[1],'exclude_end'=>core_truth(args[2]),'range_initialized'=>true)
          object['frozen']=true if (object['class'] || 'Range')=='Range'
          receiver
        else
          object[{'begin'=>'begin','end'=>'end','exclude_end?'=>'exclude_end'}.fetch(selector)]
        end
      when 'String'
        if selector=='__string_empty'
          bytes=object.fetch('bytes')
          core_error('TypeError','String storage required') unless bytes.is_a?(String) && bytes.match?(/\A(?:[0-9a-fA-F]{2})*\z/)
          bytes.empty?
        elsif selector=='__string_intern'
          intern_symbol(string_core_host(receiver))
        elsif selector=='__string_split_regexp'
          pattern=core_object(args[0])
          core_error('TypeError','Regexp required') unless pattern && pattern['kind']=='Instance' && pattern['class']=='Regexp'
          core_error('TypeError','Integer split limit required') unless args[1].is_a?(Integer)
          string_core_value(string_core_host(receiver).split(string_core_host(args[0]),args[1]))
        elsif selector=='__regexp_options'
          bits=0
          [object.fetch('bytes')].pack('H*').bytes.each do |byte|
            case byte
            when 105 then bits|=1
            when 109 then bits|=4
            when 120 then bits|=2
            else
              char=byte<128 ? byte.chr : "\\x%02X"%byte
              core_error('ArgumentError',"unknown regexp option: #{char}")
            end
          end
          bits
        else
          scalar_primitive_dispatch(receiver,selector,args,record,ins)
        end
      else
        case selector
        when '__all_symbols'
          allocate('Array','elements'=>@intern_symbols.values.map{|id|{'symbol'=>id}})
        when '__symbol_text'
          core_error('TypeError','Symbol required') unless receiver.is_a?(Hash) && receiver.key?('symbol')
          core_string(@intern_symbols.key(receiver['symbol']))
        when 'equal?' then receiver==args[0]
        when 'nil?' then receiver.nil?
        when 'frozen?' then object ? !!object['frozen'] : true
        when 'block_given?' then respond_to?(:definition_block_given?) ? definition_block_given? : !!(@initializer_frames && @initializer_frames.last && @initializer_frames.last[:block])
        when 'is_a?'
          klass=core_object(args[0]);core_error('TypeError','class or module required') unless klass && klass['kind']=='ClassRef'
          definition_ancestors(core_class(receiver)).include?(klass['name'])
        end
      end
      ensure
        @core_hash_context=previous_context
      end
    end

    def guest_file_api?(object,owner,name)
      return false unless %w[File IO].include?(owner)
      return false if guest_file_method_override?(object,owner,name)
      (object && object['kind']=='ClassRef' && owner=='File' && %w[open new].include?(name)) ||
        (object && object['kind']=='Instance' && %w[fileno path closed? close].include?(name))
    end

    def guest_random_method_override?(object,name)
      lookup_owner=object && object['kind']=='ClassRef' ? (@classes.dig('Random','singleton_class') || 'Class') : 'Random'
      !!lookup_instance_method(lookup_owner,name) || @method_native_aliases.key?("#{lookup_owner}##{name}")
    end

    def guest_random_urandom(_receiver,args,record,ins,block,keywords)
      unless @source_loader_roots
        core_error('NotImplementedError','Random.urandom is available only during initialization capture')
      end
      host_args=args.dup
      if keywords.empty? && host_args.length==1
        if core_object(host_args[0])&.[]('kind')=='String'
          host_args[0]=string_core_host(host_args[0])
        elsif !host_args[0].is_a?(Integer)
          core_error('TypeError','no implicit conversion of nil into Integer') if host_args[0].nil?
          host_args[0]=core_send(host_args[0],'__to_int')
        end
      end
      host_args << guest_file_keywords(keywords) unless keywords.empty?
      begin
        string_core_value(::Random.urandom(*host_args))
      rescue ArgumentError, TypeError => error
        core_error(error.class.name.split('::').last,error.message)
      end
    end

    def guest_file_method_override?(object,owner,name)
      lookup_owner=object && object['kind']=='ClassRef' ? (@classes.dig(owner,'singleton_class') || 'Class') : owner
      !!lookup_instance_method(lookup_owner,name) || @method_native_aliases.key?("#{lookup_owner}##{name}")
    end

    def guest_file_dispatch(receiver,object,owner,name,args,record,ins,block,keywords)
      @guest_host_files ||= {}
      if object && object['kind']=='ClassRef' && owner=='File' && %w[open new].include?(name)
        core_error('ArgumentError','wrong number of arguments') if args.empty?
        path=args[0]
        if name=='new' && path.is_a?(Integer)
          host=::File.new(path, *args.drop(1), **guest_file_keywords(keywords))
        elsif name=='open'
          core_error('ArgumentError','no keywords accepted') unless keywords.empty?
          mode=args[1] || 'r'
          perm=args[2]
          mode=string_core_host(mode) if core_object(mode)&.[]('kind')=='String'
          core_error('NotImplementedError','host-native File.open currently supports read-only modes') unless ['r','rb',::File::RDONLY].include?(mode)
          host=perm.nil? ? ::File.open(string_core_host(path), mode.is_a?(String) ? string_core_host(mode) : mode) : ::File.open(string_core_host(path), mode.is_a?(String) ? string_core_host(mode) : mode, perm)
        else
          core_error('NotImplementedError','host-native File.new currently supports file descriptors')
        end
        guest=allocate('Instance','class'=>'File','ivars'=>{})
        @guest_host_files[obj(guest).fetch('id')]=host
        return guest unless name=='open' && block
        begin
          return dispatch(block,'call',[guest],record,ins)
        ensure
          host.close unless host.closed?
        end
      end
      if object && object['kind']=='Instance' && (host=@guest_host_files&.[](object['id']))
        core_error('ArgumentError','no keywords accepted') unless keywords.empty?
        return case name
        when 'fileno' then core_arity!(args,0);host.fileno
        when 'path' then core_arity!(args,0);string_core_value(host.path)
        when 'closed?' then core_arity!(args,0);host.closed?
        when 'close'
          core_arity!(args,0);host.close
        end
      else
        core_error('IOError','uninitialized stream') if object && object['kind']=='Instance' && %w[fileno path closed? close].include?(name)
      end
      nil
    rescue ::SystemCallError, ::IOError, ::ArgumentError => error
      core_error(error.class.name.split('::').last,error.message)
    end

    def guest_file_keywords(keywords)
      keywords.each_with_object({}) do |(key,value),result|
        name=key.is_a?(Hash) && key.key?('symbol') ? @intern_symbols.key(key['symbol']) : key
        core_error('TypeError','File keyword names must be Symbols') unless name.is_a?(String)
        result[name.to_sym]=value.is_a?(Hash) && value.key?('ref') ? string_core_host(value) : value
      end
    end

    def cleanup_guest_host_files!(reachable_ids=nil)
      return unless @guest_host_files
      @guest_host_files.delete_if do |id,host|
        next false if reachable_ids && reachable_ids.include?(id)
        begin
          host.close unless host.closed?
        rescue IOError, SystemCallError
          nil
        end
        true
      end
    end

    def monitor_native_dispatch(receiver,object,name,args,record,ins,block,keywords)
      core_error('ArgumentError','native Monitor operation does not accept keywords') unless keywords.empty?
      count=object.fetch('monitor_count',0)
      owner=object['monitor_owner']
      current=core_object((@guest_fiber_current ||= allocate('Instance','class'=>'Fiber','ivars'=>{},'guest_fiber_current'=>true))).fetch('id')
      case name
      when 'initialize'
        core_arity!(args,0)
        object['monitor_owner']=nil;object['monitor_count']=0;nil
      when 'enter','mon_enter'
        core_arity!(args,0)
        core_error('ThreadError','attempt to enter a monitor owned by another fiber') if owner && owner!=current
        object['monitor_owner']=current;object['monitor_count']=count+1;nil
      when 'try_enter','mon_try_enter','try_mon_enter'
        core_arity!(args,0)
        return false if owner && owner!=current
        object['monitor_owner']=current;object['monitor_count']=count+1;true
      when 'exit','mon_exit'
        core_arity!(args,0);core_error('ArgumentError','no block given') if block
        core_error('ThreadError','current fiber not owner') unless owner==current && count.positive?
        object['monitor_count']=count-1;object['monitor_owner']=nil if count==1;nil
      when 'mon_locked?'
        core_arity!(args,0);!owner.nil?
      when 'mon_owned?'
        core_arity!(args,0);owner==current && count.positive?
      when 'mon_check_owner'
        core_arity!(args,0)
        core_error('ThreadError','current fiber not owner') unless owner==current && count.positive?
        nil
      when 'wait_for_cond'
        core_error('NotImplementedError','Monitor condition-variable wait/signal is not implemented')
      when 'synchronize','mon_synchronize'
        core_arity!(args,0);core_error('ArgumentError','no block given') if block.nil?
        monitor_native_dispatch(receiver,object,'enter',[],record,ins,nil,[])
        begin
          dispatch(block,'call',[],record,ins)
        ensure
          monitor_native_dispatch(receiver,object,'exit',[],record,ins,nil,[])
        end
      end
    end
  end
  GuestVM.prepend(GuestCoreOperations)
end
