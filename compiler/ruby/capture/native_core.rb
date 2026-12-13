# frozen_string_literal: true

require_relative 'core_installation'
require_relative 'initialization_projection'
require_relative 'native_rite'

module ChiburuPrototype
  module RubyIR
    # The core defines the target's own Object, Array, String etc. Emit writes
    # to the target tables rather than reopening the compiler's Ruby classes.
    # Request methods remain RITE. Only EXEC bodies and initializers need Ruby.
    class CoreEmitter < NativeRite
      def initialize(records)
        @records = records
      end

      def source(root)
        @pending = [root, 0]
        seen = {}
        code = +"module CoreUnits\n"
        until @pending.empty?
          id = @pending.shift
          next if seen[id]
          seen[id] = true
          code << function(@records.fetch(id), 'core.rb')
        end
        code << "end\nCoreUnits"
      end

      def initializer(id)
        "module CoreUnits\n" + function(@records.fetch(id), "core.rb") + "end"
      end

      private

      def emit(i, following)
        a,b,c = i[:args]
        op = i[:op]
        x = "r[#{a}]"
        name = @record[:symbols][b.to_i]
        key = name.inspect
        child = @record[:children]
        value = case op
        when 'MOVE','LOADSELF','LOADNIL','LOADI8',/\ALOADI_\d\z/,'RETURN','RETNIL','STOP'
          return super
        when 'ENTER'
          raise Unsupported, 'complex core initializer' unless (a & 0x3ffff).zero?
          return "raise ArgumentError unless args.size == #{a >> 18}; r.concat(args)"
        when 'CLASS','MODULE'
          "@ir.open_type(owner,#{x},#{key},#{op == 'CLASS' ? "r[#{a+1}]" : 'nil'},#{op == 'MODULE'})"
        when 'EXEC'
          id = child.fetch(b)
          @pending << id
          "@ir.body(#{id},#{x},scope)"
        when 'TDEF','SDEF'
          id = child.fetch(c)
          target = op == 'SDEF' ? "@ir.singleton(@ir.type(#{x}))" : 'owner'
          "@ir.define(#{target},#{key},#{id},scope)"
        when 'SCLASS' then "@ir.class_value(@ir.singleton(@ir.type(#{x})))"
        when 'ALIAS' then return "@ir.copy_method(owner,#{@record[:symbols].fetch(a).inspect},#{key})"
        when 'LOADSYM' then "@ir.intern_symbol(#{key})"
        when 'STRING' then "@ir.allocate('String', 'bytes'=>#{@record[:pool].fetch(b).fetch(:bytes).dump}, 'encoding'=>'binary')"
        when 'ARRAY' then "@ir.allocate('Array','elements'=>r[#{a},#{b}])"
        when 'GETCONST' then "@ir.constant(scope,#{key})"
        when 'SETCONST' then return "@ir.set_constant(owner,#{key},#{x})"
        when 'SETIV' then return "@ir.set_ivar(s,#{key},#{x})"
        when 'SSEND','SEND0','SEND'
          recv = op == 'SSEND' ? 's' : x
          raise Unsupported, "core send #{name}" unless %w[new freeze include private module_function run].include?(name) && c.to_i < 15
          "@ir.core_#{name}(#{recv},*r[#{a+1},#{c.to_i}])"
        else
          raise Unsupported, "core declaration #{@record[:id]}:#{i[:pc]} #{op}"
        end
        "#{x}=#{value}"
      end
    end

    class NativeCore
      include CoreInstallation
      include InitializationProjection
      prepend InitializationScalarParity
      prepend InitializationFixedBindings
      prepend InitializationIntrinsicLinker
      include ClosureClassContract

      def initialize(bytes)
        @rite = RiteLite.new(bytes)
        @source_digest = Digest::SHA256.hexdigest(bytes)
        @heap, @refs, @intern_symbols = {}, {}, {}
        @next_id, @token = 1, 0
        @methods, @method_visibility, @record_nesting, @record_owners = {}, {}, {}, {}
        @method_definition_names, @method_definition_tokens = {}, {}
        @method_native_aliases, @method_closures, @method_ruby2_keywords, @irep_ruby2_keywords = {}, {}, {}, {}
        @global_variables, @scalar_constants, @guest_environment_values = {}, {}, {}
        @visibility_profile = true
        @main_object = allocate('Instance','class'=>'Object','ivars'=>{},'main'=>true)
        @classes = {}
        # Reserved IDs of the sealed core before loading any library RITE.
        {'Object'=>1,'Class'=>2,'Chiburu'=>3,'Host'=>4,'Integer'=>5,'String'=>6,'Numeric'=>7,
         'Array'=>11,'Hash'=>12,'Symbol'=>70,'NilClass'=>71,'TrueClass'=>72,'FalseClass'=>73,
         'Kernel'=>68,'IO'=>74,'File'=>75,'Method'=>76,'UnboundMethod'=>77}.each do |name,id|
          entry = @classes[name] = {'id'=>id,'super'=>{'Object'=>nil,'Integer'=>7,'File'=>74}.fetch(name,1)}
          entry['builtin'] = true unless %w[Class Chiburu Host].include?(name)
          entry['file_constants_core'] = 'path-separators-v1' if %w[IO File].include?(name)
        end
        @classes['Object']['constants'] = %w[Method UnboundMethod].to_h { |name| [name,class_value(name)] }
      end

      def build(bytes)
        raise ArgumentError, 'start Ruby with RUBY_BOX=1' unless defined?(Ruby::Box) && Ruby::Box.enabled?
        install_core(bytes)
        body(0,@main_object,[])
        project_init_apis.publish
      ensure
        @units&.instance_variable_set(:@ir,nil)
      end

      def install_core_declarations(root)
        @emitter = CoreEmitter.new(@rite.records)
        source = @emitter.source(root)
        @box = Ruby::Box.new
        @units = @box.eval(source)
        @units.instance_variable_set(:@ir,self)
        body(root,class_value('Object'),[])
      end

      def body(id,receiver,outer)
        # Preserve serialized IDs: lexical environment and visibility scope
        # formerly occupied two transient heap slots for each entered body.
        @next_id += 2
        scope = outer
        unless id.zero? || @installed_core_roots.include?(id)
          scope = @record_nesting[id] = [type(receiver),*outer]
        end
        @units.public_send("f#{id}",receiver,scope)
      end

      def allocate(kind,fields)
        id = @next_id
        @next_id += 1
        @heap[id] = {'id'=>id,'kind'=>kind,'frozen'=>kind=='Float'}.merge(fields)
        {'ref'=>id}
      end

      def string_core_value(value)
        case value
        when Float then allocate('Float','bits'=>[value].pack('E').unpack1('Q<'))
        when String then allocate('String','bytes'=>value.unpack1('H*'),'encoding'=>'binary','string_mode'=>'utf8')
        else value
        end
      end

      def class_value(name)
        @refs[name] ||= allocate('ClassRef','name'=>name)
      end

      def definition_roots
        [@main_object,*@classes.values.flat_map { |entry| entry.fetch('constants',{}).values + entry.fetch('ivars',{}).values }]
      end

      def symbol(record,index)
        record[:symbols].fetch(index)
      end

      def intern_symbol(name)
        @intern_symbols[name] ||= @intern_symbols.size + 1
        name.to_sym
      end

      def type(ref)
        @heap.fetch(ref.fetch('ref')).fetch('name')
      end

      def open_type(owner,namespace,name,parent,mod)
        owner = namespace ? type(namespace) : (owner || 'Object')
        full = owner == 'Object' ? name : "#{owner}::#{name}"
        base = parent ? type(parent) : 'Object'
        if (entry = @classes[full])
          raise Unsupported, "core type mismatch: #{full}" if !!entry['module'] != mod
          raise Unsupported, "superclass mismatch: #{full}" if parent && entry['super'] != @classes.fetch(base)['id']
          entry['reopened'] = true unless mod
        else
          entry = @classes[full] = {'id'=>next_class_id,'super'=>mod ? nil : @classes.fetch(base)['id']}
          entry['module'] = true if mod
          singleton(base) unless mod
        end
        intern_symbol(full)
        set_constant(owner,name,class_value(full))
      end

      def next_class_id
        @classes.values.map { |entry| entry['id'] }.max + 1
      end

      def singleton(name)
        entry = @classes.fetch(name)
        entry['singleton_class'] ||= begin
          base = @classes.find { |_,row| row['id'] == entry['super'] }
          parent = base ? singleton(base.first) : 'Class'
          key = "SingletonClass:#{name}"
          @classes[key] = {'id'=>next_class_id,'super'=>@classes.fetch(parent)['id'],'singleton_of'=>name,'frozen'=>false}
          key
        end
      end

      def constant(scope,name)
        [*scope,'Object'].each do |owner|
          table = @classes.fetch(owner).fetch('constants',{})
          return table[name] if table.key?(name)
        end
        raise Unsupported, "unknown core constant #{name}"
      end

      def set_constant(owner,name,value)
        (@classes.fetch(owner || 'Object')['constants'] ||= {})[name] = value
      end

      def set_ivar(receiver,name,value)
        entry = @heap.fetch(receiver.fetch('ref'))
        entry = @classes.fetch(entry.fetch('name')) if entry['kind'] == 'ClassRef'
        (entry['ivars'] ||= {})[name] = value
      end

      def define(owner,name,id,scope)
        intern_symbol(name)
        key = "#{owner}##{name}"
        @record_nesting[id] = scope
        @record_owners[id] = scope.first
        @methods[key] = id
        @method_definition_names[key] = name
        @method_definition_tokens[key] = (@token += 1)
        @method_visibility[key] = %w[initialize initialize_copy].include?(name) ? 'private' : 'public'
        name.to_sym
      end

      def copy_method(owner,name,original,target=owner)
        intern_symbol(name)
        from, to = "#{owner}##{original}", "#{target}##{name}"
        @token += 1
        [@methods,@method_definition_names,@method_definition_tokens,@method_visibility].each { |table| table[to] = table.fetch(from) }
      end

      def core_include(receiver,ref)
        owner = type(receiver)
        list = (@classes.fetch(owner)['includes'] ||= [])
        list.unshift(type(ref)) unless list.include?(type(ref))
        receiver
      end

      def core_private(receiver,*names)
        owner = type(receiver)
        raise Unsupported, 'implicit private in core' if names.empty?
        names.each { |name| @method_visibility["#{owner}##{name}"] = 'private' }
      end

      def core_module_function(receiver,*names)
        owner = type(receiver)
        names.each { |name| copy_method(owner,name.to_s,name.to_s,singleton(owner)) }
        core_private(receiver,*names)
      end

      def core_new(receiver,*args)
        name = type(receiver)
        ref = allocate('Instance','class'=>name,'ivars'=>{})
        if (id = @methods["#{name}#initialize"])
          @box.eval(@emitter.initializer(id)) unless @units.respond_to?("f#{id}")
          @next_id += 2
          @units.public_send("f#{id}",ref,@record_nesting.fetch(id),[],args)
        elsif !args.empty?
          raise Unsupported, "missing core initializer for #{name}"
        end
        ref
      end

      def core_freeze(ref)
        @heap.fetch(ref.fetch('ref'))['frozen'] = true
        ref
      end

      def core_run(receiver,ref)
        raise Unsupported, 'invalid core bootstrap' unless type(receiver) == 'Chiburu'
        @root_app_id = ref.fetch('ref')
        ref
      end
    end
  end
end
