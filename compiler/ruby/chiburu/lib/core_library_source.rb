# frozen_string_literal: true
require_relative 'core_find_aot'
require_relative 'core_operations'
module ChiburuPrototype
  module CoreLibrarySource
    BASE=%w[array.rb array_ext.rb hash.rb string.rb].freeze
    PARITY=%w[comparable.rb comparable_ext.rb enumerable.rb enumerable_ext.rb numeric.rb conversions.rb kernel.rb mixins.rb range.rb enumerator.rb mutex.rb set.rb struct.rb data.rb string_format.rb pack.rb base64.rb time.rb regexp.rb encoding.rb file.rb].freeze
    def self.source
      root=File.join(__dir__,'core')
      paths=BASE.map{|name|File.join(root,name)}+PARITY.map{|name|File.join(root,'parity',name)}.select{|path|File.file?(path)}
      paths.map{|path|File.read(path)}.join("\n")+"\nclass Hash\n alias filter select\n alias filter! select!\n alias update merge!\nend\n"
    end
    def self.aot_snapshot(snapshot)
      return snapshot unless snapshot['core_records_roots']
      snapshot=PackFormatSpecialization.apply(snapshot)
      copy=Marshal.load(Marshal.dump(snapshot))
      admitted=Array(copy.dig('pack_format_specialization','changes')).to_h{|c|[c['method'],c['irep']]}
      if admitted.key?('String#unpack') && copy['core_methods']['String#unpack1']
        admitted['String#unpack1']=copy['core_methods']['String#unpack1']
      end
      admitted={} unless ENV['CHIBURU_CORE_CODEC_AOT']=='1'
      core={};pending=copy['core_records_roots'].dup
      until pending.empty?
        id=pending.pop;next if core[id]
        core[id]=true;pending.concat(copy['ireps'].fetch(id).fetch('children',[]))
      end
      admitted['Array#find']=copy['core_methods']['Array#find'] if CoreFindAot.admitted?(snapshot,copy,core)
      base64_names = base64_apis_reached(copy, core)
      install_base64_aot_helpers!(copy, admitted, base64_names) if base64_names.any? && base64_core_api_proven?(snapshot)
      fixed_keep=CoreFixedBindings.aot_closure!(copy,admitted)
      if copy['methods'].any?{|name,id|core[id] && !name.split('#',2).last.start_with?('__chiburu_internal_base64_')} || copy['objects'].any?{|object|object['kind']=='Closure' && core[object['irep']]}
        raise Unsupported,'captured core Ruby method or closure requires VM execution'
      end
      # Keep record IDs stable. The AOT backend implements admitted standard
      # methods itself; unselected VM library bodies cannot change its proof.
      copy['ireps'].each do |record|
        if core[record['id']] && !admitted.value?(record['id']) && !fixed_keep[record['id']]
          record.merge!('symbols'=>[],'pool'=>[],'catch_handlers'=>[],'instructions'=>[])
        end
      end
      admitted.each do |key,id|
        if key=='Array#find'
          CoreFindAot.specialize!(copy['ireps'][id])
          next
        end
        next if key.split('#',2).last.start_with?("\0fixed:")
        next if key.start_with?('SingletonClass:Base64#')
        if key=='Array#pack' || key=='String#unpack1'
          change=copy['pack_format_specialization']['changes'].find{|c|c['method']==(key=='String#unpack1' ? 'String#unpack' : key)}
          source=change['ruby_source']
          if key=='String#unpack1'
            source=source.sub('def unpack(format)','def unpack1(format)').sub(/result\s*\n end\nend\n\z/,"result[0]\n end\nend\n")
          end
          source=source.gsub(/\bout<</,'out=out+').gsub('codec_out<<','codec_out=codec_out+').gsub('value.is_a?(Numeric)','(value.is_a?(Integer) || value.is_a?(Float))')
          record=PackFormatSpecialization.compile(source);record['id']=id;copy['ireps'][id]=record
        end
        record=copy['ireps'][id]
        record['instructions'].each_with_index do |ins,index|
          if ins['op']=='SSEND' && ins['args'][2]==1 && record['symbols'][ins['args'][1]]=='raise'
            klass=record['instructions'][index-1]
            name=klass && klass['op']=='GETCONST' && record['symbols'][klass['args'][1]]
            if %w[TypeError RangeError ArgumentError].include?(name)
              klass.merge!('op'=>'LOADNIL','args'=>[klass['args'][0]])
              ins.merge!('op'=>'APPSPLATERROR','args'=>[ins['args'][0]])
              if name=='TypeError';ins['array_type_error']=name
              else;ins['array_size_error']=name;ins['array_error_class']=name
              end
              next
            end
          end
          next unless ins['op']=='SEND' && ins['args'][2]==1 && record['symbols'][ins['args'][1]]=='is_a?'
          klass=record['instructions'][index-1];receiver=record['instructions'][index-2]
          next unless klass && klass['op']=='GETCONST' && receiver && receiver['op']=='MOVE'
          name=record['symbols'][klass['args'][1]]
          next unless %w[Integer String Float].include?(name)
          a=ins['args'][0];r=receiver['args'][1]
          next unless receiver['args'][0]==a && klass['args'][0]==a+1
          ins.merge!('op'=>'APPCLASSIS','args'=>[a,r,0],'splat_class'=>name,'class_name'=>name)
          branch=record['instructions'][index+1]
          if branch && %w[JMPIF JMPNOT].include?(branch['op']) && branch['args'][0]==a
            branch['splat_class_test']={'class'=>name,'receiver'=>r}
          end
        end
        record['aot_codec_method']=key
      end
      copy['methods'].merge!(admitted)
      CoreOperations.validate_aot!(copy)
      copy.delete('core_methods');copy.delete('core_records_roots')
      copy
    end

    def self.base64_apis_reached(snapshot, core)
      public_apis = %w[encode64 decode64 strict_encode64 strict_decode64 urlsafe_encode64 urlsafe_decode64]
      roots = snapshot.fetch('methods', {}).values + snapshot.fetch('objects', []).filter_map { |object| object['irep'] if object['kind'] == 'Closure' }
      visited = {}; found_apis = {}
      until roots.empty?
        id = roots.pop
        next if core[id] || visited[id]
        visited[id] = true
        record = snapshot.fetch('ireps').fetch(id)
        roots.concat(record.fetch('children', []))
        instructions = record.fetch('instructions', [])
        instructions.each_with_index do |ins, index|
          next unless %w[SEND SEND0 SSEND SSEND0].include?(ins['op'])
          name = record.fetch('symbols').fetch(ins['args'][1])
          next unless public_apis.include?(name)
          receiver = ins['args'][0]
          write_ops = %w[MOVE LOADI8 LOADINEG LOADI__1 LOADI_0 LOADI_1 LOADI_2 LOADI_3 LOADI_4 LOADI_5 LOADI_6 LOADI_7 LOADI16 LOADI32 LOADSYM LOADNIL LOADTRUE LOADFALSE GETCONST GETMCNST GETIV GETCV GETGV STRING ARRAY ARRAY2 HASH SEND SEND0 SSEND SSEND0]
          prior = (index - 1).downto(0).find do |position|
            previous = instructions[position]
            write_ops.include?(previous['op']) && previous.fetch('args', [])[0] == receiver
          end
          next unless prior
          previous = instructions[prior]
          if previous['op'] == 'GETCONST' && record.fetch('symbols').fetch(previous['args'][1]) == 'Base64'
            found_apis[name] = true
          end
        end
      end
      found_apis.keys.sort
    end

    # Treat the gem's captured API bodies as compiler-only, statically called
    # helpers. They remain ordinary Ruby bodies and continue to use the shared
    # String codec lowering; class-object SEND dispatch is intentionally not
    # inferred from a method name alone.
    def self.install_base64_aot_helpers!(copy, admitted, names)
      helpers = names + ((names & %w[strict_decode64 urlsafe_decode64]).any? ? %w[__base64_validate_strict base64_digit] : [])
      root = copy.fetch('objects').find { |object| object['id'] == copy.fetch('root_app_id') }
      app_owner = root && root['class']
      raise Unsupported, 'Base64 helper lowering requires a captured application instance' unless app_owner
      helper_ids = {}
      helpers.uniq.each do |name|
        source_key = "SingletonClass:Base64##{name}"
        id = copy.fetch('core_methods')[source_key]
        raise Unsupported, "Base64 core helper missing: #{name}" unless id
        if [source_key, "Base64##{name}"].any? { |key| copy.fetch('methods').key?(key) }
          raise Unsupported, "Base64 API override prevents native helper lowering: #{name}"
        end
        validate_base64_helper_scope!(copy.fetch('ireps').fetch(id), name)
        selector = "__chiburu_internal_base64_#{name}"
        if copy.fetch('methods').key?("App##{selector}") || copy.fetch('ireps').any? { |record| record.fetch('symbols', []).include?(selector) }
          raise Unsupported, "Base64 internal helper selector collision: #{selector}"
        end
        copy['methods']["App##{selector}"] = id
        # The instance receiver analyzer uses the actual app class to prove
        # that this compiler-only method body is reachable from the rewritten
        # SEND. The ordinary VM snapshot is untouched, so this alias is never
        # installed into guest method lookup.
        raise Unsupported, "Base64 helper collides with application method: #{selector}" if copy.fetch('methods').key?("#{app_owner}##{selector}")
        copy['methods']["#{app_owner}##{selector}"] = id
        admitted["App##{selector}"] = id
        helper_ids[id] = true
      end

      selected = names.to_h { |name| [name, "__chiburu_internal_base64_#{name}"] }
      helper_selectors = helpers.to_h { |name| [name, "__chiburu_internal_base64_#{name}"] }
      copy.fetch('ireps').each do |record|
        instructions = record.fetch('instructions')
        instructions.each_with_index do |ins, index|
          next unless %w[SEND SEND0 SSEND SSEND0].include?(ins['op'])
          selector = record.fetch('symbols').fetch(ins['args'][1])
          if selected.key?(selector) && %w[SEND SEND0].include?(ins['op']) && base64_constant_receiver?(record, ins)
            definition = base64_receiver_definition(record, ins)
            raise Unsupported, "Base64 class receiver has additional observable uses at IREP #{record['id']} PC #{ins['pc']}" unless definition && base64_receiver_only_used_for_call?(instructions, definition, index, ins['args'][0])
            # The trusted wrapper bodies do not inspect or return self. Their
            # only self use is an internal validation helper, also rewritten
            # below. Materializing a module ClassRef is therefore unnecessary.
            definition['op'] = 'LOADSELF'
            definition['args'] = [ins['args'][0]]
            ins['base64_core_api_call'] = {'api'=>selector,'proof'=>'core-api-loader-event+Object::Base64-ClassRef+captured-singleton-method-id'}
            ins['op'] = ins['op'].start_with?('SEND0') ? 'SSEND0' : 'SSEND'
            ins['args'][1] = intern_selector(record, selected.fetch(selector))
          elsif helper_ids[record['id']] && helper_selectors.key?(selector) && %w[SSEND SSEND0].include?(ins['op'])
            ins['args'][1] = intern_selector(record, helper_selectors.fetch(selector))
          end
        end
      end
    end

    def self.base64_receiver_definition(record, ins)
      receiver = ins['args'][0]
      record.fetch('instructions').take_while { |candidate| candidate['pc'] < ins['pc'] }.reverse.find do |candidate|
        writes = %w[MOVE LOADI8 LOADINEG LOADI__1 LOADI_0 LOADI_1 LOADI_2 LOADI_3 LOADI_4 LOADI_5 LOADI_6 LOADI_7 LOADI16 LOADI32 LOADSYM LOADNIL LOADTRUE LOADFALSE GETCONST GETMCNST GETIV GETCV GETGV STRING ARRAY ARRAY2 HASH SEND SEND0 SSEND SSEND0]
        writes.include?(candidate['op']) && candidate.fetch('args', [])[0] == receiver
      end
    end

    def self.base64_receiver_only_used_for_call?(instructions, definition, call_index, receiver)
      def_index = instructions.index(definition)
      return false unless def_index && def_index < call_index
      start_pc = definition['pc']; end_pc = instructions[call_index]['pc']
      # A linear definition is sufficient only when control flow cannot skip
      # or re-enter the region. This conservative check rejects branch joins;
      # a future CFG reaching-definition proof can widen it safely.
      instructions.each do |candidate|
        next unless %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(candidate['op'])
        target = base64_jump_target(instructions, candidate)
        return false if target && target >= start_pc && target <= end_pc
        return false if candidate['pc'] > start_pc && candidate['pc'] < end_pc
      end
      instructions[(def_index + 1)...call_index].all? do |candidate|
        !base64_instruction_reads_register?(candidate, receiver)
      end
    end

    def self.base64_jump_target(instructions, ins)
      op = ins['op']; offset = op == 'JMP' || op == 'JMPUW' ? ins.dig('args', 0) : ins.dig('args', 1)
      index = instructions.index(ins)
      next_pc = instructions[index + 1]&.fetch('pc') || ins['pc']
      offset -= 65_536 if offset && offset >= 32_768
      offset && next_pc + offset
    end

    def self.base64_instruction_reads_register?(ins, register)
      op = ins['op']; a, b, c = ins.fetch('args', [])
      reads = case op
      when 'MOVE' then [b]
      when 'ARRAY' then (a + 1...a + b + 1).to_a
      when 'ARRAY2' then (b...b + c).to_a
      when 'HASH' then (a + 1...a + b * 2 + 1).to_a
      when 'EQ', 'LT', 'LE', 'GT', 'GE', 'ADD', 'SUB', 'MUL', 'DIV', 'ADDI', 'ADDILV', 'SUBI', 'SUBILV', 'STRCAT', 'GETIDX', 'SETIDX' then [a, a + 1, a + 2]
      when 'JMPIF', 'JMPNOT', 'JMPNIL' then [a]
      when 'SEND', 'SSEND', 'SENDB', 'SSENDB'
        call = defined?(AppKeywordEntry) ? AppKeywordEntry.decode_call(c) : {positional_count: c.to_i & 15, packed_positional: false}
        [a, *((a + 1)..(a + call[:positional_count])).to_a]
      when 'SEND0', 'SSEND0' then [a]
      when 'SETIV', 'SETGV', 'SETCV', 'SETUPVAR', 'RETURN', 'RETURN_BLK', 'RAISEIF' then [a]
      when 'LOADSELF', 'LOADNIL', 'LOADTRUE', 'LOADFALSE', 'LOADI8', 'LOADINEG', 'LOADI__1', 'LOADI_0', 'LOADI_1', 'LOADI_2', 'LOADI_3', 'LOADI_4', 'LOADI_5', 'LOADI_6', 'LOADI_7', 'LOADI16', 'LOADI32', 'LOADSYM', 'GETCONST', 'GETMCNST', 'GETIV', 'GETCV', 'GETGV', 'STRING', 'ENTER', 'NOP', 'DEBUG', 'JMP', 'JMPUW', 'BLOCK', 'LAMBDA', 'KEY_P', 'KARG', 'KEYEND' then []
      else
        return true
      end
      reads.include?(register)
    rescue ArgumentError, TypeError
      true
    end

    def self.validate_base64_helper_scope!(record, name)
      forbidden = %w[RETSELF GETIV SETIV GETUPVAR SETUPVAR]
      if record.fetch('instructions').any? { |ins| forbidden.include?(ins['op']) }
        raise Unsupported, "Base64 helper #{name} observes self or captures lexical state"
      end
      true
    end

    def self.intern_selector(record, selector)
      record['symbols'] << selector
      record['symbols'].length - 1
    end

    def self.base64_constant_receiver?(record, ins)
      receiver = ins['args'][0]
      previous = record.fetch('instructions').take_while { |candidate| candidate['pc'] < ins['pc'] }.reverse.find do |candidate|
        writes = %w[MOVE LOADI8 LOADINEG LOADI__1 LOADI_0 LOADI_1 LOADI_2 LOADI_3 LOADI_4 LOADI_5 LOADI_6 LOADI_7 LOADI16 LOADI32 LOADSYM LOADNIL LOADTRUE LOADFALSE GETCONST GETMCNST GETIV GETCV GETGV STRING ARRAY ARRAY2 HASH SEND SEND0 SSEND SSEND0]
        writes.include?(candidate['op']) && candidate.fetch('args', [])[0] == receiver
      end
      previous && previous['op'] == 'GETCONST' && record.fetch('symbols').fetch(previous['args'][1]) == 'Base64'
    end

    def self.base64_core_api_proven?(snapshot)
      loader = snapshot.fetch('source_loader', {})
      event = loader.fetch('events', []).any? do |row|
        row['kind'] == 'core_require' && row['feature'] == 'base64' && row['implementation'] == 'chiburu-core-base64-v1'
      end
      return false unless event
      ref = snapshot.dig('classes', 'Object', 'constants', 'Base64')
      return false unless ref.is_a?(Hash) && ref['ref']
      object = snapshot.fetch('objects').find { |candidate| candidate['id'] == ref['ref'] }
      object && object['kind'] == 'ClassRef' && object['name'] == 'Base64' &&
        snapshot.fetch('classes').key?('SingletonClass:Base64')
    end
  end
end
