# frozen_string_literal: true

module ChiburuBuild
  # The optimizer sees an unknown UTF-8 String, even on the first build.
  # No result of evaluating a literal can then depend on its old spelling.
  class TextParameters
    attr_reader :values

    def initialize
      @ids = {}
      @values = {}
    end

    def initialize_copy(original)
      super
      @ids = @ids.dup
      @values = @values.dup
    end

    def record(row, origin, generated: false)
      fixed = row.fetch('generated_sites', []).map { |s| s.fetch('pc') }.max
      instructions = row.fetch('instructions')
      # A factory followed by a bind_call consumer needs static arguments.
      # Preserve the entire record, including literal keys copied through
      # locals before the factory call (see staged_call::consumer).
      return row if factory_consumer?(instructions)
      pool = row.fetch('pool')
      uses = instructions.group_by { |ins| ins['args'][1] if %w[STRING SYMBOL LOADL].include?(ins['op']) }
      changes = {}
      decimals = {}
      instructions.each_with_index do |ins, i|
        # Parameterize numeric arguments of guards. A number passed to
        # other calls can be a selector or part of a response contract.
        use = instructions[i+1] or next
        if !generated && (value = self.class.immediate(ins)) && %w[SSEND SEND].include?(use['op'])
          base, _, count = use['args']
          branch = instructions[i+2]
          if count.between?(1, 14) && ins['args'].first == base + count &&
             branch && %w[JMPIF JMPNOT].include?(branch['op']) && branch['args'].first == base
            id = @ids[[origin, :immediate, i]] ||= @ids.size
            @values[id] = value.to_s
            decimals[i] = id
          end
        end
        next unless ins['op'] == 'STRING'
        index = ins['args'][1]
        next if fixed && uses.fetch(index).any? { |site| site.fetch('pc') <= fixed }
        item = pool.fetch(index)
        next unless item['bytes'] && uses.fetch(index).all? { |s| s['op'] == 'STRING' }
        # Prefer values passed to the caller. Keys and selectors often
        # need their concrete contents for successful specialization.
        next unless %w[RETURN HASH LOADSYM SETIV].include?(use['op']) ||
          (use['op'] == 'SSEND' && use['args'][2].between?(1, 14)) ||
          (generated && use['op'] == 'SEND0' && use['args'][0] == ins['args'][0])
        value = [item.fetch('bytes')].pack('H*').force_encoding('UTF-8')
        next unless value.valid_encoding? && !value.empty?
        id = @ids[[origin, index]] ||= @ids.size
        @values[id] = value
        changes[index] = id
      end
      return row if changes.empty? && decimals.empty?
      code = instructions.map.with_index do |ins, i|
        dst, index = ins['args']
        if (id = decimals[i])
          ins.merge('op'=>'DECIMAL_PARAM', 'args'=>[dst, id])
        elsif ins['op'] == 'STRING' && (id = changes[index])
          ins.merge('op'=>'TEXT_PARAM', 'args'=>[dst, id])
        else
          ins
        end
      end
      data = pool.dup
      changes.each_key { |index| data[index] = {} }
      row.merge('instructions'=>code, 'pool'=>data)
    end

    def generated(query, result)
      return result unless result && result['records']
      key = Digest::SHA256.hexdigest(JSON.generate(query))
      rows = result.fetch('records').map.with_index { |row,i| record(row, [key,i], generated:true) }
      rows.each do |row|
        row.fetch('generated_sites', []).each { |site| site.delete('original_sha256') }
        row.delete('position')
      end
      result.merge('records'=>rows, 'digest'=>Digest::SHA256.hexdigest(JSON.generate([key, rows])))
    end

    def factory_consumer?(instructions)
      instructions.each_with_index.any? do |ins, i|
        next unless %w[SSEND SSEND0].include?(ins['op'])
        j = i + 1
        j += 1 while instructions[j] && %w[MOVE LOADSELF].include?(instructions[j]['op'])
        use = instructions[j]
        j > i + 1 && use && %w[SEND SENDB].include?(use['op']) &&
          use['args'][2] == 2 && use['args'].first == ins['args'].first
      end
    end

    def source_values
      slots = @ids.filter_map { |key, id| id if key.first.is_a?(Integer) }
      @values.slice(*slots)
    end

    def slot(*key) = @ids[key]

    def self.immediate(ins)
      _, high, low = ins['args']
      case ins['op']
      when 'LOADI8' then high
      when 'LOADINEG' then -high
      when 'LOADI16' then high >= 32768 ? high - 65536 : high
      when 'LOADI32' then (high >= 32768 ? high - 65536 : high) * 65536 + low
      end
    end
  end

  # Build a scatter/gather plan once, in original section order. Body
  # ordinals, function types, calls and global indices never move.
  class EditLinker
    attr_reader :recompiled

    def initialize(bytes, report, inputs)
      raise 'unverified template' unless report.fetch('sha256') == Digest::SHA256.hexdigest(bytes)
      @inputs = inputs.transform_keys { |key| Integer(key) }
      cursor = 0
      @sections = []
      %w[text_parameters predicates].each do |kind|
        next unless (table = report[kind])
        prefix = bytes.byteslice(cursor...table.fetch('length'))
        first = table.fetch('start')
        slots = table.fetch('slots').map do |start, stop, id|
          prior = bytes.byteslice(first...start)
          first = stop
          [prior, id]
        end
        cursor = table.fetch('end')
        @sections << [kind, prefix, slots, bytes.byteslice(first...cursor)]
      end
      # The private section belongs to the unlinked template. Keep the
      # published module stripped, including for instruction measurement.
      @suffix = bytes.byteslice(cursor...report.fetch('editOffset', bytes.bytesize))
      @compiled = {}
    end

    def link(values, predicates)
      @recompiled = Set.new
      # Check all observed contexts, even when the optimizer removed
      # the last caller. A new exception in a dead result is observable.
      cache = {}
      @inputs.each do |id, bounds|
        function = predicates.fetch(id)
        old, bytes = @compiled[id]
        unless old == function.expression
          bytes = function.emit(bounds)
          @recompiled.add(id)
        end
        cache[id] = [function.expression, bytes]
      end
      output = +''.b
      @sections.each do |kind, prefix, slots, tail|
        payload = +''.b
        slots.each do |prior, id|
          field = kind == 'predicates' ? cache.fetch(id).last : values.fetch(id).b
          payload << prior << leb(field.bytesize) << field
        end
        payload << tail
        output << prefix << leb(payload.bytesize) << payload
      end
      @compiled = cache
      output << @suffix
    end

    private

    def leb(n)
      bytes = +''.b
      while n >= 128
        bytes << ((n & 127) | 128)
        n >>= 7
      end
      bytes << n
    end
  end
end
