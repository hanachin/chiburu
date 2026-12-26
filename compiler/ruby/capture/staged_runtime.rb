# frozen_string_literal: true

module ::NativeRiteRuntime
  # Run only the generator. A bind_call on its generated method is the
  # boundary between known computation and execution in the request.
  def stage(query, root, references, &validate)
    locals = {}.compare_by_identity
    receiver = if (nodes = query['objects'])
      stage_objects(nodes, locals, references).first
    else
      stage_reference(references, query.fetch('receiver'))
    end
    raise 'generator receiver changed' unless NAME.bind_call(TYPE.bind_call(receiver)) == query.fetch('owner')
    selector = query.fetch('factory').to_sym
    method = METHOD.bind_call(receiver, selector)
    definition = @definitions.dig(token(method.owner),selector)
    raise 'factory changed' unless definition && definition[:irep] == query['rid']
    args = query.fetch('arguments').map { |item| stage_value(item) }
    before = args.map { |value| value.dup if Hash === value }
    input = query.fetch('keys').to_h { |key| [stage_value(key), nil] }
    # GETIDX can bypass invoke. Do not allow even a truth test of a
    # placeholder to influence the program we generate.
    input.define_singleton_method(:[]) { |*| throw :stage_refusal, 'request values needed during partial evaluation' }
    input.freeze
    block = proc { throw :stage_refusal, 'generator invoked a request block' } if query.fetch('block')
    marker = Object.new
    @file_inputs = {}
    @stage = {receiver: receiver, input: input, marker: marker, block: block, unavailable: query.fetch('unavailable', []),
              locals: locals, local_tables: {}, writes: {}, root: root, reads: {}, calls: 0, tables: {}, references: references, validate: validate}
    product = SEND.bind_call(receiver, selector, *args)
    consumer = product.public_method(query.fetch('consumer'))
    result = consumer.call(receiver, input, &block)
    return unless @stage[:body]
    raise 'expected a direct return from generated code' unless marker.equal?(result)
    deletes = []
    before.each_with_index do |original,index|
      next unless original
      after = args.fetch(index)
      raise 'unsupported argument mutation' unless after.all? { |k,v| original.key?(k) && original[k].equal?(v) }
      original.each_key do |k|
        deletes << [index, Symbol === k ? {sym: k} : k] unless after.key?(k)
      end
    end
    @stage.slice(:body, :scope, :writes, :reads).merge(files: @file_inputs.keys, deletes: deletes, tables: @stage[:tables].keys,
      local_tables: @stage[:local_tables].keys)
  end

  def stage_saved(obj)
    @stage[:references][@objects[obj]]
  end

  def stage_reference(references, ref)
    token = references.key(ref) or raise 'unknown saved object'
    @objects.key(token) or raise 'missing saved object'
  end

  # Allocate shells without invoking guest constructors. Edges use query
  # indices so cycles and aliases survive, including a reference to self.
  def stage_objects(nodes, locals, references)
    objects = nodes.map do |node|
      next {} if node['table']
      name = node.fetch('class')
      klass = @objects.each_key.find { |obj| Class === obj && NAME.bind_call(obj) == name }
      raise "unknown staged class #{name}" unless klass
      ALLOCATE.bind_call(klass)
    end
    objects.each_with_index do |obj,index|
      locals[obj] = index
      nodes[index].fetch('fields', {}).each do |key,item|
        value = if Hash === item && item.key?('local')
          objects.fetch(item['local'])
        elsif Hash === item && item.key?('ref')
          stage_reference(references, item)
        else
          stage_value(item)
        end
        WRITE.bind_call(obj,key,value)
      end
      FREEZE.bind_call(obj) if nodes[index]['frozen']
    end
    objects
  end

  def stage_read(obj,key,value)
    receiver = obj.equal?(@stage[:receiver])
    return if receiver && @stage[:writes].key?(key)
    if (index = @stage[:locals][obj])
      throw :stage_refusal, {need_field: [index, key]} unless IVARS.bind_call(obj).include?(key)
      return
    end
    return unless receiver
    @stage[:reads][key] = case value
    when Symbol then {sym: value}
    when String, Integer, true, false, nil then value
    else stage_saved(value) || raise('unknown initialized field')
    end
  end

  def stage_value(value)
    return value unless Hash === value
    return value.fetch('sym').to_sym if value.key?('sym')
    value.fetch('pairs').to_h { |key, val| [stage_value(key),stage_value(val)] }
  end

  def stage_bind(method,args,block)
    stage = @stage
    raise 'ambiguous generated call' if stage[:body]
    raise 'expected unchanged dynamic arguments' unless args.size == 2 && args[0].equal?(stage[:receiver]) &&
      args[1].equal?(stage[:input]) && block.equal?(stage[:block])
    body = evaluated_body(method)
    raise 'not a generated method' unless body&.start_with?('def ')
    method.bind(stage[:receiver])
    context = @eval_contexts.fetch(ISEQ.of(method))
    scope = @bindings.fetch(context).last
    stage[:body] = body
    stage[:scope] = scope.map { |mod| NAME.bind_call(mod) }
    stage[:marker]
  end

  def stage_guard(obj,key,args,kw={},block=nil)
    stage = @stage
    throw :stage_refusal, 'partial evaluation budget exceeded' if (stage[:calls] += 1) > 50_000
    throw :stage_refusal, 'non-tail use of generated code' if stage[:body]
    if File.equal?(obj)
      return if %i[join dirname basename extname expand_path].include?(key)
      throw :stage_refusal, 'unsupported file operation' unless %i[read binread file? exist?].include?(key)
      path = File.expand_path(args.first)
      root = stage[:root] + '/'
      throw :stage_refusal, 'read outside application' unless path.start_with?(root) &&
        (!File.exist?(path) || File.realpath(path).start_with?(root))
      return
    end
    if obj.equal?(stage[:input]) && key != :keys
      throw :stage_refusal, 'request values needed during partial evaluation'
    end
    if Hash === obj && (index = stage[:locals][obj]) && key == :[]=
      stage[:local_tables][index] = true
    elsif Hash === obj && (ref = stage_saved(obj)) && key == :[]=
      stage[:tables][ref.fetch('ref')] = true
    elsif (stage_saved(obj) || stage[:locals].key?(obj)) && (%i[<< []= clear delete replace update store].include?(key) || key.to_s.end_with?('!') && key != :!)
      throw :stage_refusal, 'generator mutates initialized state'
    end
    return if key == :super
    # The transpiler handles these reads directly. They have no matching
    # CRuby Method object and never invoke a guest method.
    return if backref_read?(obj,key,args,kw,block)
    method = METHOD.bind_call(obj,key)
    # Native attr_readers bypass the transpiled GETIV helper.
    if stage[:locals].key?(obj) && @generated.dig(token(method.owner), method.original_name)
      throw :stage_refusal, 'unsupported generated writer' if method.original_name.end_with?('=')
      stage_read(obj, :"@#{method.original_name}", nil)
      return
    end
    return if method.source_location&.first == __FILE__
    # Allow pure core operations and the mechanisms used to install, retain
    # and remove a generated method. Never dispatch arbitrary IO or processes.
    return if %i[! != * + +@ - / % << <=> == === =~ > < >= <= [] []= abs autoload? b bind_call
      block_given? call class class_eval module_eval compile const_defined? const_get count current
      default_external default_internal delete downcase dummy? dump dup each empty? encoding equal? eval fetch
      force_encoding freeze frozen? has_key? include? inject inspect instance_method join keys
      __dir__ first last length map match? member? method object_id remove_method require require_relative respond_to?
      scan singleton_class size sort sort! split superclass synchronize to_hash to_int to_s to_str
      valid_encoding?].include?(key)
    return if key == :new && Class === obj && !(obj <= IO) && !(obj <= Thread) && !(obj <= Dir)
    throw :stage_refusal, "unsupported build-time operation #{key}"
  end
end
