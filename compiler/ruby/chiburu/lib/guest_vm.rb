# frozen_string_literal: true
require 'json'
require 'digest'
require_relative 'rite_lite'

module ChiburuPrototype
  class Unsupported < StandardError; end
  class Captured < StandardError; end

  # Guest values are JSON-safe: nil/bool/int scalars or {'ref'=>numeric ID}.
  # No Host Ruby String/Array/Hash is used as an identity-bearing guest value.
  class GuestVM
    attr_reader :heap, :classes, :methods, :root_app_id, :rite

    def initialize(bytes)
      @rite = RiteLite.new(bytes)
      @source_digest = Digest::SHA256.hexdigest(bytes)
      @heap = {}
      @next_id = 1
      @classes = { 'Object' => { 'id' => 1, 'super' => nil },
                   'Class' => { 'id' => 2, 'super' => 1 },
                   'Chiburu' => { 'id' => 3, 'super' => 1 },
                   'Host' => { 'id' => 4, 'super' => 1 },
                   'Integer' => { 'id' => 5, 'super' => 7, 'builtin' => true },
                   'String' => { 'id' => 6, 'super' => 1, 'builtin' => true },
                   'Numeric' => { 'id' => 7, 'super' => 1, 'builtin' => true },
                   'Array' => { 'id' => 0, 'super' => 1, 'builtin' => true },
                   'Hash' => { 'id' => 0, 'super' => 1, 'builtin' => true } }
      if @rite.records.any?{|record|record[:instructions].any?{|ins|ins[:op]=='SSEND' && record[:symbols][ins[:args][1]]=='raise'}}
        @classes['Kernel']={ 'id' => 8, 'super' => 1, 'builtin' => true }
        @classes['Exception']={ 'id' => 9, 'super' => 1, 'builtin' => true }
        @classes['RuntimeError']={ 'id' => 10, 'super' => 9, 'builtin' => true }
      end
      # Collection classes need stable positive IDs before reopening/subclassing.
      @classes['Array']['id'] = 11
      @classes['Hash']['id'] = 12
      if @rite.records.any?{|record|record[:instructions].any?{|ins|ins[:op]=='MATCHERR'}}
        @classes['Kernel'] ||= { 'id' => 8, 'super' => 1, 'builtin' => true }
        @classes['Exception'] ||= { 'id' => 9, 'super' => 1, 'builtin' => true }
        @classes['StandardError'] ||= { 'id' => (@classes.values.map{|entry|entry['id']}+ClosureValues::CLASS_IDS.values).max + 1, 'super' => @classes['Exception']['id'], 'builtin' => true }
        @classes['NoMatchingPatternError'] ||= { 'id' => (@classes.values.map{|entry|entry['id']}+ClosureValues::CLASS_IDS.values).max + 1, 'super' => @classes['StandardError']['id'], 'builtin' => true }
      end
      @classes['Object']['builtin'] = true
      %w[Float Range Symbol Enumerable].each do |name|
        present=@rite.records.any?{|r|r[:symbols].include?(name) || (name=='Symbol' && r[:instructions].any?{|i|i[:op]=='SDEF'}) || (name=='Float' && r[:pool].any?{|p|p.key?(:float)}) || (name=='Range' && r[:instructions].any?{|i|i[:op].start_with?('RANGE_')})}
        @classes[name]={'id'=>(@classes.values.map{|c|c['id']}+ClosureValues::CLASS_IDS.values).max+1,'super'=>name=='Float' ? 7 : 1,'builtin'=>true} if present
      end
      if @rite.records.any?{|r|r[:instructions].any?{|i|%w[ARYCAT ARYSPLAT].include?(i[:op])}}
        @classes['Exception'] ||= {'id'=>9,'super'=>1,'builtin'=>true}
        @classes['RuntimeError'] ||= {'id'=>10,'super'=>9,'builtin'=>true}
        %w[StandardError TypeError NilClass TrueClass FalseClass Symbol].each do |name|
          parent=name=='TypeError' ? @classes['StandardError']['id'] : (name=='StandardError' ? 9 : 1)
          @classes[name] ||= {'id'=>(@classes.values.map{|c|c['id']}+ClosureValues::CLASS_IDS.values).max+1,'super'=>parent,'builtin'=>true}
        end
      end
      @scalar_constants = {}
      @methods = {}
      @root_app_id = nil
      @main_object = allocate('Instance','class'=>'Object','ivars'=>{},'main'=>true)
    end

    def ref(id) = { 'ref' => id }
    def obj(value) = @heap.fetch(value.fetch('ref'))
    def allocate(kind, fields)
      id = @next_id
      @next_id += 1
      @heap[id] = { 'id' => id, 'kind' => kind }.merge(fields)
      ref(id)
    end

    def class_value(name) = allocate('ClassRef', 'name' => name)
    def symbol(record, index) = record.fetch(:symbols).fetch(index)
    def literal(record, index)
      entry = record.fetch(:pool).fetch(index)
      raise Unsupported, "IREP #{record[:id]} pool #{index}: not a string" unless entry[:type] == 0 || entry[:type] == 2
      allocate('String', 'bytes' => entry[:bytes], 'frozen' => false, 'encoding' => 'binary')
    end

    def run_initialization
      execute(0, @main_object, [])
      raise Unsupported, 'Chiburu.run(app) was not reached' unless @root_app_id
      self
    rescue Captured
      self
    end

    def execute(irep_id, self_value, arguments)
      record = @rite.records.fetch(irep_id)
      regs = Array.new(record[:nregs])
      regs[0] = self_value
      arguments.each_with_index { |value, i| regs[i + 1] = value }
      record[:instructions].each do |ins|
        op = ins[:op]
        a, b, c = ins[:args]
        case op
        when 'NOP', 'DEBUG' then nil
        when 'ENTER' then admit_legacy_entry!(record,ins,arguments)
        when 'MOVE' then regs[a] = regs[b]
        when 'LOADSELF' then regs[a] = self_value
        when 'LOADNIL' then regs[a] = nil
        when 'LOADTRUE' then regs[a] = true
        when 'LOADFALSE' then regs[a] = false
        when 'LOADI8' then regs[a] = b
        when 'LOADINEG' then regs[a] = -b
        when 'LOADI__1' then regs[a] = -1
        when /\ALOADI_([0-7])\z/ then regs[a] = Regexp.last_match(1).to_i
        when 'LOADI16' then regs[a] = b >= 32_768 ? b - 65_536 : b
        when 'LOADI32' then regs[a] = (b << 16 | c) >= 2**31 ? (b << 16 | c) - 2**32 : (b << 16 | c)
        when 'LOADL'
          literal=record[:pool].fetch(b)
          regs[a]=literal.key?(:float) ? allocate('Float', 'bits'=>literal[:float_bits]) : literal.fetch(:integer)
        when 'LOADSYM' then regs[a] = intern_symbol(symbol(record,b))
        when 'SYMBOL' then regs[a] = intern_symbol([record[:pool].fetch(b).fetch(:bytes)].pack('H*').force_encoding(Encoding::UTF_8))
        when 'INTERN'
          source=core_object(regs[a])
          core_error('TypeError','no implicit conversion of String into Symbol') unless source && source['kind']=='String'
          regs[a]=intern_symbol([source.fetch('bytes')].pack('H*').force_encoding(Encoding::UTF_8))
        when 'STRING' then regs[a] = literal(record, b)
        when 'ARRAY'
          regs[a] = allocate('Array', 'elements' => regs[a, b])
        when 'HASH'
          entries = b.times.map { |i| [insertion_hash_key(regs[a + i * 2]), regs[a + i * 2 + 1]] }
          regs[a] = allocate('Hash', 'entries' => entries)
        when 'GETIDX', 'GETIDX0'
          operands=ClosureValues.index_read_operands(op,ins[:args])
          receiver=regs[operands[:receiver]]
          key=operands.key?(:key_constant) ? operands[:key_constant] : regs[operands[:key_register]]
          regs[a]=core_index_read(receiver,key)
        when 'SETIDX'
          regs[a]=core_index_write(regs[a],regs[a+1],regs[a+2])
        when 'SETIV'
          unsupported(record,ins,'write to frozen Instance') if obj(self_value)['frozen']
          definition_write_ivar(self_value,symbol(record,b),regs[a])
        when 'GETIV'
          regs[a] = definition_ivars(self_value).fetch(symbol(record,b),nil)
        when 'OCLASS' then regs[a] = class_value('Object')
        when 'SETCONST' then capture_scalar_constant(record, ins, symbol(record,b), regs[a])
        when 'GETCONST'
          name = symbol(record, b)
          regs[a] = captured_guest_constant(record, ins, name)
        when 'CLASS' then regs[a]=definition_class(symbol(record,b),regs[a],regs[a+1])
        when 'EXEC'
          child=record[:children].fetch(b)
          regs[a]=definition_execute_class(child,regs[a])
        when 'TCLASS' then regs[a]=class_value(definition_owner)
        when 'METHOD'
          regs[a] = allocate('MethodRef', 'irep' => record[:children].fetch(b))
        when 'DEF'
          owner = obj(regs[a]).fetch('name')
          method = obj(regs[a + 1])
          unsupported(record, ins, 'DEF needs METHOD') unless method['kind'] == 'MethodRef'
          register_guest_method(owner, symbol(record, b), method.fetch('irep'))
          regs[a] = intern_symbol(symbol(record, b))
        when 'TDEF'
          owner = definition_owner
          register_guest_method(owner, symbol(record, b), record[:children].fetch(c))
          regs[a] = intern_symbol(symbol(record, b))
        when 'SSEND', 'SSEND0', 'SEND', 'SEND0'
          argc = %w[SSEND0 SEND0].include?(op) ? 0 : c
          unsupported(record, ins, 'variable arguments or block') if argc.nil? || argc >= 127
          receiver = op.start_with?('SSEND') ? self_value : regs[a]
          regs[a] = dispatch(receiver, symbol(record, b), regs[(a + 1)...(a + 1 + argc)], record, ins)
        when 'RETURN' then return regs[a]
        when 'RETSELF' then return self_value
        when 'RETTRUE' then return true
        when 'RETFALSE' then return false
        when 'RETNIL' then return nil
        when 'STOP' then return nil
        else unsupported(record, ins)
        end
      end
      nil
    end

    def dispatch(receiver, name, args, record, ins)
      value = core_object(receiver)
      if value && value['kind'] == 'ClassRef'
        owner = value['name']
        if owner == 'Object' && name == '__ENCODING__'
          unsupported(record, ins, '__ENCODING__ requires sealed zero-argument lookup') unless args.empty? && !@methods.key?('Object#__ENCODING__') && !@methods.key?('Class#__ENCODING__')
          # Chiburu's String core is the UTF-8 profile, independent of host encoding.
          return allocate('String', 'bytes'=>'UTF-8'.unpack1('H*'), 'encoding'=>'binary')
        end
        if owner == 'Object' && name == 'const_defined?'
          unsupported(record, ins, 'Object.const_defined? requires one simple constant name') unless args.length == 1
          unsupported(record, ins, 'Object.const_defined? lookup is overridden') if @methods.key?('Object#const_defined?') || @methods.key?('Class#const_defined?')
          key = args[0]
          constant = if key.is_a?(Hash) && key.key?('symbol')
                       @intern_symbols.key(key['symbol'])
                     elsif key.is_a?(Hash) && key.key?('ref') && obj(key)['kind'] == 'String'
                       [obj(key)['bytes']].pack('H*')
                     end
          unsupported(record, ins, 'Object.const_defined? requires a simple constant name') unless constant && /\A[A-Z][A-Za-z0-9_]*\z/.match?(constant)
          # Only a positive captured class binding proves existence. Missing
          # runtime builtins must not be mistaken for nonexistent constants.
          return true if @classes.key?(constant) || @scalar_constants.key?(constant)
          unsupported(record, ins, 'constant absence is not proven')
        end
        return nil if owner == 'Chiburu' && name == 'focus' && args.empty?
        if owner == 'Chiburu' && name == 'run' && args.size == 1
          app = obj(args[0])
          unsupported(record, ins, 'run argument must be instance') unless app['kind'] == 'Instance'
          @root_app_id = app['id']
          raise Captured
        end
        if name == 'new' && args.empty?
          instance = allocate('Instance', 'class' => owner, 'ivars' => {})
          initializer = lookup_instance_method(owner,'initialize')
          execute(initializer, instance, []) if initializer
          return instance
        end
      end
      unsupported(record, ins, "dispatch #{value ? value['kind'] : core_class(receiver)}##{name}")
    end

    def guest_equal?(left, right)
      return left == right unless left.is_a?(Hash) && right.is_a?(Hash) && left.key?('ref') && right.key?('ref')
      a = obj(left)
      b = obj(right)
      return left == right unless a['kind'] == 'String' && b['kind'] == 'String'
      a.fetch('bytes') == b.fetch('bytes') && a.fetch('encoding') == b.fetch('encoding')
    end

    def unsupported(record, ins, detail = nil)
      location = ins ? "PC #{ins[:pc]} #{ins[:op]}" : 'PC unavailable'
      raise Unsupported, "IREP #{record[:id]} #{location}#{detail ? ": #{detail}" : ''}"
    end

    def snapshot
      raise ArgumentError, 'run initialization first' unless @root_app_id
      # Retain class and method graph, but omit abandoned initialization frames
      # and temporary MethodRef/ClassRef objects not reachable from the app.
      live = {}
      visit = lambda do |id|
        return if live[id]
        value = @heap.fetch(id)
        live[id] = value
        edges = case value['kind']
                when 'Instance' then value.fetch('ivars').values
                when 'Array' then value.fetch('elements')
                when 'Hash' then value.fetch('entries').flatten(1)
                else []
                end
        edges.each { |edge| visit.call(edge.fetch('ref')) if edge.is_a?(Hash) && edge.key?('ref') }
      end
      visit.call(@root_app_id)
      definition_roots.each{|value|visit.call(value['ref']) if value.is_a?(Hash) && value.key?('ref')} if respond_to?(:definition_roots)
      { 'schema_version' => 2, 'abi_version' => 'chiburu-wat-v1',
        'builtin_semantics' => 'sealed-core-v1',
        'value_codec' => 'tagged-i64-v1', 'heap_codec' => 'header32-v1',
        'source_digest' => @source_digest,
        'mrbc_format' => 'RITE0400', 'root_app_id' => @root_app_id,
        'classes' => @classes, 'methods' => @methods,
        'main_object_id' => @main_object.fetch('ref'),
        'objects' => live.values.sort_by { |v| v['id'] },
        'ireps' => @rite.records }
    end
  end
end

require_relative 'guest_closures'

require_relative 'guest_object_graph'

require_relative 'guest_observations'

require_relative 'guest_arithmetic'

require_relative 'guest_array_opcodes'
require_relative 'guest_hash_api'

require_relative "hash_errors"

require_relative "guest_hash_core"
require_relative 'guest_restore'
require_relative 'guest_array_ext'
require_relative 'guest_string_core'
require_relative 'guest_array_initialize'

require_relative 'guest_proc_api'

require_relative 'guest_visibility'

require_relative 'guest_scalar_constants'
require_relative 'guest_core_definitions'

require_relative 'guest_collection_parity'
require_relative 'guest_scalar_parity'

require_relative 'guest_core_operations'
require_relative 'core_fixed_bindings'

require_relative 'guest_method_values'
require_relative 'guest_reflection'
require_relative 'guest_source_loader'
require_relative 'guest_init_runtime_apis'
require_relative 'core_intrinsic_linker'
