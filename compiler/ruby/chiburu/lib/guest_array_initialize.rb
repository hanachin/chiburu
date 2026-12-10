# frozen_string_literal: true
module ChiburuPrototype
  module GuestArrayInitialize
    def dispatch(receiver, name, args, record, ins, block: nil, keywords: [])
      value = core_object(receiver)
      if value && value['kind'] == 'Array' && %w[send __send__ public_send].include?(name)
        core_arity!(args, 1..)
        method = args[0].is_a?(Hash) && args[0].key?('symbol') ? @intern_symbols.key(args[0]['symbol']) : nil
        method = [core_object(args[0])['bytes']].pack('H*') if core_object(args[0])&.[]('kind') == 'String'
        core_error('TypeError', 'method name must be Symbol or String') unless method
        return dispatch(receiver, method, args.drop(1), record, ins, block: block, keywords: keywords)
      end
      if value && value['kind']=='ClassRef' && definition_native_ancestor?(value['name'],'Array') && name=='[]'
        core_error('ArgumentError','native operation does not accept explicit keywords') unless keywords.empty?
        return allocate('Array','elements'=>args.dup,'class'=>value['name'],'ivars'=>{})
      end
      if value && value['kind'] == 'ClassRef' && definition_native_ancestor?(value['name'],'Array') && name == 'new'
        @object_graph_used = true
        receiver = allocate('Array', 'elements' => [], 'class'=>value['name'], 'ivars'=>{})
        method=lookup_instance_method(value['name'],'initialize')
        if method
          execute(method,receiver,args,block:block,keywords:keywords)
          return receiver
        end
      elsif value && value['kind'] == 'Array' && name == 'initialize'
        method = lookup_instance_method(value['class'] || 'Array', name)
        return execute(method, receiver, args, block: block, keywords: keywords) if method
      else
        return super
      end
      core_error('ArgumentError', 'native operation does not accept explicit keywords') unless keywords.empty?
      home = block && core_object(block)
      bind = home && home['kind'] == 'Closure' && home.dig('break_home', 'state') == 'unbound'
      if bind
        @initializer_scope_counter = (@initializer_scope_counter || 0) + 1
        scope = @initializer_scope_counter
        (@initializer_frames ||= []) << { scope: scope, id: record[:id], env: nil }
        home['break_home'] = { 'state' => 'active', 'scope' => scope, 'scope_irep' => record[:id] }
      end
      begin
        guest_array_initialize(receiver, args, block)
      rescue GuestVM::GuestControl => control
        return control.value if bind && control.kind == 'BREAK_TO' && control.target == scope
        raise
      ensure
        if bind
          @initializer_frames.pop
          home['break_home']['state'] = 'inactive'
        end
      end
    end

    def guest_array_initialize(receiver, args, block)
      array = obj(receiver)
      core_mutable!(array)
      core_arity!(args, 0..2)
      if args.length == 1 && !args[0].is_a?(Integer)
        converted = core_try_conversion(args[0], 'to_ary', 'Array')
        if converted
          core_mutable!(array)
          array['elements'] = obj(converted)['elements'].dup
          return receiver
        end
      end
      count = args.empty? ? 0 : core_send(args[0], '__to_int')
      core_error('ArgumentError', 'negative or excessive array size') if count < 0 || count > 131_000
      core_mutable!(array)
      if count.zero?
        array['elements'] = [] if args.empty? || !block
        return receiver
      end
      count.times do |index|
        item = block ? core_call(block, [index]) : args[1]
        core_mutable!(array)
        items = array['elements']
        items[index] = item
        items.slice!((index + 1)..)
      end
      receiver
    end
  end
  GuestVM.prepend(GuestArrayInitialize)
end
module ChiburuPrototype
  module GuestArrayInitializeClosures
    def snapshot
      native_blocks=@rite.records.any? do |record|
        record[:instructions].any?{|ins|(%w[SEND SEND0 SENDB].include?(ins[:op]) && record[:symbols][ins[:args][1]]=='initialize') || (ins[:op]=='SENDB' && record[:symbols][ins[:args][1]]=='new' && record[:symbols].include?('Array')) || (ins[:op]=='LOADSYM' && record[:symbols][ins[:args][1]]=='initialize')}
      end
      if native_blocks
        @object_graph_used=true
        closure_class_contract!
      end
      data=super
      if native_blocks
        data['closure_codec']=ClosureValues::VERSION
        data['closure_contract']=ClosureValues.manifest(class_ids:ClosureValues::CLASS_IDS.to_h{|name,_|[name,@classes.fetch(name).fetch('id')]})
      end
      data
    end
  end
end

ChiburuPrototype::GuestVM.prepend(ChiburuPrototype::GuestArrayInitializeClosures)
