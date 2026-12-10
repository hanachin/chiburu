# frozen_string_literal: true
module ChiburuPrototype
  class Unsupported < StandardError; end unless const_defined?(:Unsupported, false)
  # One contract for the saved graph and the request-side arena. Cell/Env
  # retain their Gate36 layout; a Proc Value is distinct from a control token.
  module ClosureValues
    VERSION = 'closure-env-cell-v2'
    SCHEMA_VERSION = 3
    CLOSURE_KIND = 10
    CLOSURE_BYTES = 104
    OFFSETS = { code: 32, flags: 36, self: 40, env: 48, return_owner: 56,
                return_guard_env: 64, break_owner: 72, upper_scope: 80,
                target_state: 84, home_env: 88, visibility_scope: 96 }.freeze
    STRICT = 1
    ORPHAN = 2
    LAMBDA_HOME = 4
    RUBY2_KEYWORDS = 8
    INACTIVE_HOME = 1
    INACTIVE_BREAK = 2
    PROC_INVOCATION_KIND = 5
    CLASS_IDS = { 'Proc' => 64, 'StandardError' => 65, 'ArgumentError' => 66,
                  'LocalJumpError' => 67, 'Kernel' => 68, 'Exception' => 69,
                  'RuntimeError' => 10 }.freeze

    # Existing raise snapshots already assign these two sealed ancestor IDs.
    LEGACY_CLASS_IDS = { 'Kernel' => 8, 'Exception' => 9 }.freeze

    def self.manifest(class_ids: CLASS_IDS)
      { 'version' => VERSION, 'snapshot_schema' => SCHEMA_VERSION,
        'kind' => CLOSURE_KIND, 'bytes' => CLOSURE_BYTES,
        'offsets' => OFFSETS.transform_keys(&:to_s), 'proc_invocation_kind' => PROC_INVOCATION_KIND,
        'class_ids' => class_ids, 'saved_control_home' => 'inactive-descriptor',
        'wire_exposure' => false, 'data_lifetime' => 'request-arena' }
    end

    def self.index_read_operands(operation, args)
      destination, receiver = args
      case operation
      when 'GETIDX' then { destination: destination, receiver: destination, key_register: destination + 1 }
      when 'GETIDX0' then { destination: destination, receiver: receiver, key_constant: 0 }
      else raise Unsupported, "#{operation}: not an indexed read"
      end
    end

    # Select the profile from reachable request code, even when initialization
    # has no saved Closure. Ordinary literal yielding remains on schema2.
    def self.request_closure_constructor?(records, methods, root_class: 'App', classes: nil, objects: {}, root_object: nil)
      read = ->(record, key) { record.fetch(key) { record.fetch(key.to_sym) } }
      lookup=lambda do |klass,name|
        seen={}
        while klass
          break if seen[klass];seen[klass]=true
          found=methods["#{klass}##{name}"];break found if found
          parent=classes && classes[klass] && classes[klass]['super']
          klass=classes && classes.find{|_,value|value['id']==parent}&.first
        end
      end
      entry = lookup.call(root_class,'call')
      return false unless entry
      queue = [[entry,root_class,root_object]]; seen = {}
      until queue.empty?
        id,klass,receiver = queue.shift
        next if seen[[id,klass,receiver && receiver['id']]]
        seen[[id,klass,receiver && receiver['id']]] = true
        record = records.fetch(id)
        first=read.call(record,'instructions').first
        return true if first && read.call(first,'op')=='ENTER' && (read.call(first,'args').first & 1)==1
        instructions = read.call(record, 'instructions')
        instructions.each_with_index do |instruction, index|
          op = read.call(instruction, 'op'); args = read.call(instruction, 'args')
          return true if op == 'LAMBDA'
          return true if %w[SEND SSEND].include?(op) && read.call(record,'symbols').fetch(args[1])=='method'
          if %w[SSENDB SENDB].include?(op) && args[2]<16
            register=args[0]+args[2]+1
            instructions[0...index].reverse_each do |definition|
              operands=read.call(definition,'args');definition_op=read.call(definition,'op')
              next unless operands[0]==register
              next if %w[ENTER NOP DEBUG SETIV SETUPVAR SETIDX JMP JMPUW JMPIF JMPNOT JMPNIL].include?(definition_op)
              if definition_op=='MOVE' then register=operands[1];next;end
              return true if definition_op=='LOADSYM'
              break
            end
          end
          if op=='SENDB' && %w[reduce each].include?(read.call(record,'symbols').fetch(args[1]))
            register=args[0]
            instructions[0...index].reverse_each do |definition|
              operands=read.call(definition,'args');definition_op=read.call(definition,'op')
              next unless operands[0]==register
              next if %w[ENTER NOP DEBUG SETIV SETUPVAR SETIDX ARYCAT ARYPUSH JMP JMPUW JMPIF JMPNOT JMPNIL].include?(definition_op)
              if definition_op=='MOVE' then register=operands[1];next;end
              return true if %w[ARRAY ARRAY2 ARYSPLAT APOST].include?(definition_op)
              value=definition_op=='GETIV' && receiver && receiver.fetch('ivars',{})[read.call(record,'symbols').fetch(operands[1])]
              return true if value.is_a?(Hash) && objects[value['ref']] && objects[value['ref']]['kind']=='Array'
              break
            end
          end
          if op == 'SENDB' && read.call(record, 'symbols').fetch(args[1]) == 'new'
            register = args[0]
            # Follow the concrete receiver definition, not merely the
            # presence of a Proc constant somewhere in this IREP.
            instructions[0...index].reverse_each do |definition|
              definition_op = read.call(definition, 'op')
              operands = read.call(definition, 'args')
              next unless operands[0] == register
              next if %w[ENTER NOP DEBUG SETIV SETUPVAR SETIDX JMP JMPUW JMPIF JMPNOT JMPNIL].include?(definition_op)
              if definition_op == 'MOVE'
                register = operands[1]
                next
              end
              return true if definition_op == 'GETCONST' && read.call(record, 'symbols').fetch(operands[1]) == 'Proc'
              break
            end
          end
          if %w[SSEND SSEND0 SSENDB].include?(op)
            name = read.call(record, 'symbols').fetch(args[1])
            target = lookup.call(klass,name)
            return true if op == 'SSENDB' && %w[proc lambda].include?(name) && !target
            return true if name=='block_given?' && !target
            return true if target && op!='SSENDB' && read.call(records.fetch(target),'instructions').any?{|candidate|read.call(candidate,'op')=='BLKCALL'}
            queue << [target,klass,receiver] if target
          end
          if receiver && %w[SEND SEND0 SENDB].include?(op)
            register=args[0]
            instructions[0...index].reverse_each do |definition|
              definition_op=read.call(definition,'op');operands=read.call(definition,'args')
              next unless operands[0]==register
              next if %w[ENTER NOP DEBUG SETIV SETUPVAR SETIDX JMP JMPUW JMPIF JMPNOT JMPNIL].include?(definition_op)
              if definition_op=='MOVE' then register=operands[1];next;end
              value=definition_op=='GETIV' && receiver.fetch('ivars',{})[read.call(record,'symbols').fetch(operands[1])]
              object=value.is_a?(Hash) && objects[value['ref']]
              if object && object['kind']=='Instance'
                target=lookup.call(object['class'],read.call(record,'symbols').fetch(args[1]))
                queue << [target,object['class'],object] if target
              end
              break
            end
          end
          if %w[SEND SEND0].include?(op) && read.call(record,'symbols').fetch(args[1])=='new'
            register=args[0]
            instructions[0...index].reverse_each do |definition|
              definition_op=read.call(definition,'op');operands=read.call(definition,'args')
              next unless operands[0]==register
              next if %w[ENTER NOP DEBUG SETIV SETUPVAR SETIDX JMP JMPUW JMPIF JMPNOT JMPNIL].include?(definition_op)
              if definition_op=='MOVE' then register=operands[1];next;end
              if definition_op=='GETCONST'
                allocated=read.call(record,'symbols').fetch(operands[1]);init=lookup.call(allocated,'initialize')
                queue << [init,allocated] if init
              end
              break
            end
          end
          queue << [read.call(record, 'children').fetch(args[1]),klass,receiver] if op == 'BLOCK'
        end
      end
      false
    end

    # The caller supplies Array recognition/allocation. This is shared by
    # the concrete initializer and request formal-binding adapters.
    module PositionalEntry
      def self.decode(aspec)
        { required: (aspec >> 18) & 31, optional: (aspec >> 13) & 31,
          rest: (aspec >> 12) & 1, post: (aspec >> 7) & 31,
          keywords: (aspec >> 2) & 31, keyword_rest: (aspec >> 1) & 1,
          block: aspec & 1, no_block: (aspec >> 23) & 1 }
      end

      def self.arity_error(spec,argc,strict:)
        minimum=spec[:required]+spec[:post];maximum=minimum+spec[:optional]
        return nil unless strict && (argc<minimum || (spec[:rest]==0 && argc>maximum))
        expected=spec[:rest]==1 ? "#{minimum}+" : (minimum==maximum ? minimum.to_s : "#{minimum}..#{maximum}")
        "wrong number of arguments (given #{argc}, expected #{expected})"
      end

      def self.bind(aspec, arguments, strict:, array_elements:, make_array:, missing_value: nil)
        spec = decode(aspec)
        raise Unsupported, 'keyword ENTER requires the keyword/Symbol profile' if spec[:keywords] != 0 || spec[:keyword_rest] != 0
        required, optional, rest, post = spec.values_at(:required, :optional, :rest, :post)
        count = required + optional + rest + post
        args = arguments.dup
        if (error=arity_error(spec,args.length,strict:strict))
          return {error:error}
        end
        if !strict && count > 1 && args.length == 1
          expanded = array_elements.call(args.first)
          args = expanded.dup if expanded
        end
        # Loose Proc/block calls ignore surplus positional values when there
        # is no rest parameter. Trim before reserving post arguments so an
        # optional parameter followed by post parameters binds left-to-right
        # from the supplied block tuple (mruby's block destructuring rule).
        args = args.take(count) if !strict && rest.zero? && args.length > count
        # Post arguments cannot steal required arguments when a loose Proc
        # receives too few values. The missing post slots contain Ruby nil.
        available_post = [post, [args.length - required, 0].max].min
        front_count = args.length - available_post
        values = Array.new(count, missing_value)
        [required + optional, front_count].min.times { |i| values[i] = args[i] }
        available_post.times { |i| values[required + optional + rest + i] = args[front_count + i] }
        if rest == 1
          values[required + optional] = make_array.call(args[(required + optional)...front_count] || [])
        end
        { values: values, optional_supplied: [[args.length - required - post, 0].max, optional].min,
          spec: spec }
      end
    end
  end
end
