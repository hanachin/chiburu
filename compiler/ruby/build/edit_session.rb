# frozen_string_literal: true
require 'set'
require_relative 'text_parameters'
require_relative 'edit_checkpoints'
require_relative 'edit_predicates'
require_relative 'edit_worker'

module ChiburuBuild
  # One process owns a private initialized Box. Stage generators run in
  # children and cannot leak their changes into subsequent compilations.
  class EditSession
    class SyntaxFailure < StandardError; end
    OPERATORS = %w[< <= > >= == != + - * /].freeze

    attr_reader :checkpoints, :worker, :revision

    def initialize(pipeline)
      @pipeline = pipeline
      @base = File.dirname(pipeline.entry)
      @parameters = TextParameters.new
      @regions = EditPredicates.new
      @checkpoints = EditCheckpoints.new(pipeline.paths.fetch('prepared'))
      @worker = EditWorker.new
      @stages = {}
      @observed = Set.new
      @definitions = Set.new
      @lines = Hash.new { |h, id| h[id] = Set.new }
      @predicates = {}
      @early_files = Set.new
      @units = {}
      @initial_inputs = @pipeline.app_dependencies(plan: {})
      @changes = {}
      @added = []
      @pending = {}
      @modified = Set.new
      @options = JSON.parse(ENV.fetch('CHIBURU_BUILD_OPTIONS', '{}'))
    end

    def prepare(snapshot, image)
      @image = image
      @pending = inputs if @pending.empty?
      @stages.each_value { |row| @early_files.merge(row.fetch('files')) }
      @stages.clear
      observe(image.fetch('box').eval('NativeRiteRuntime::ENTERED.keys'))
      loader = snapshot.fetch('source_loader')
      @roots = loader.fetch('source_roots')
      @sources = image.fetch('plan').fetch('files').filter_map do |unit|
        path = unit.fetch('path')
        next unless path.start_with?(@base + '/') && path.end_with?('.rb') && @roots[path]
        next if path.start_with?(@base + '/vendor/')
        next if image.fetch('plan').fetch('file_inputs', []).include?(path)
        editable = image.fetch('session').editable_unit(unit)
        [path, editable] if editable
      end.to_h
      paths = loader.fetch('record_paths')
      @next_record = snapshot.fetch('ireps').length
      targets = []
      rows = snapshot.fetch('ireps').map do |row|
        id = row.fetch('id')
        unit = @sources[paths[id] || paths[id.to_s]]
        next row if @observed.include?(id) || !unit
        targets << id
        row = @regions.record(row) unless ENV['CHIBURU_EDIT_REGIONS'] == '0'
        # A lowered literal carries static operands, including the token
        # used to match the call against the recorded source site.
        next row if unit.fetch('regexp_literal_encoding_sites', []).any? do |site|
          row.fetch('symbols').include?(site.fetch('synthetic_name'))
        end
        @parameters.record(row, id)
      end
      snapshot.merge('ireps'=>rows, 'edit_records'=>targets)
    end

    def stage(query, result)
      if query['path_operation'] && result&.key?('value')
        @predicates[[query['path_operation'], query['arguments'].first]] = result['value']
      end
      return result unless result && result['records']
      result.fetch('files').each { |file| @pending[file] ||= digest(file) }
      result = JSON.parse(JSON.generate(result))
      @stages[query] = @parameters.generated(query, result)
    end

    def observe(ids)
      raise EditCheckpoints::Invalid unless @modified.disjoint?(ids)
      ids.each do |item|
        if item.is_a?(Integer)
          @observed.add(item)
        elsif item.first == 'definition'
          @definitions.add(item[1])
        else
          @lines[item[1]].add(item[2])
        end
      end
    end

    def finish(directory)
      size = JSON.parse(File.read(File.join(@pipeline.directory, 'static/compiled/app.size.json')))
      manifest = JSON.parse(File.read(File.join(@pipeline.directory, 'static/compiled/manifest.json')))
      @linker = EditLinker.new(File.binread(File.join(directory, 'app.wasm')), size,
        manifest.fetch('edit_integer_inputs', {}))
      @report = JSON.parse(File.read(File.join(directory,'release.json')))
      @release = File.join(@pipeline.directory, 'static/release')
      @last = inputs
      raise EditCheckpoints::Invalid unless @last.slice(*@pending.keys) == @pending
      # Ruby units always compare against the original Box. The generated
      # methods, in contrast, belong to the most recent full analysis.
      @original = @last.merge(@original ? @original.slice(*@units.keys) : {})
      @baseline = @parameters.dup
      @unit_values ||= @parameters.source_values
      @baseline.values.merge!(@unit_values)
      @sources.each do |path, unit|
        next if @units.key?(path)
        raise EditCheckpoints::Invalid unless @original[path] == unit['sha256']
        @units[path] = [unit, records(@image.fetch('session').original_unit(path), path)]
      end
      @functions ||= @regions.defaults
      write(directory, @parameters.values, @functions)
    end

    def refresh
      return :rebuild unless @predicates.all? { |args, answer| @pipeline.file_predicate(*args) == answer }
      current = inputs
      return :unchanged if current == @last
      return :rebuild unless current.keys == @original.keys
      changed = current.keys.select { |file| current[file] != @original[file] }
      return :rebuild unless (@early_files & changed).empty?
      parameters = @baseline.dup
      staged = @stages.values.flat_map { |row| row.fetch('files') }
      changes = {}
      functions = @regions.defaults
      modified = Set.new
      @prefixes = {}
      @new_records = []
      changed.each do |file|
        if staged.include?(file)
          return :rebuild if @initial_inputs.include?(file) || @units.key?(file) || @image.fetch('plan').fetch('file_inputs', []).include?(file)
          next
        end
        return :rebuild unless @units.key?(file) && update_unit(file, parameters.values, changes, modified, functions)
      end
      @modified = modified
      structural = changes != @changes || @added != @new_records
      can_resume = @worker.available? && @checkpoints.independent?(changes)
      @stages.each do |query, before|
        next if (before.fetch('files') & changed).empty?
        result = @pipeline.evaluate(query)
        return :rebuild unless result && result['records']
        after = parameters.generated(query, JSON.parse(JSON.generate(result)))
        can_resume = false if before != after
        structural ||= before != after
      end
      return :rebuild unless inputs == current
      if structural
        @pending = current.dup
        @changes = changes
        @added = @new_records
        @functions = functions
        @parameters = parameters
        if can_resume
          @revision = @checkpoints.start(changes, resume: true, added: @added).merge(prefixes: @prefixes)
          return :resumed
        end
        return replay
      end
      write(@release, parameters.values, functions)
      @last = current
      @linker.recompiled.empty? ? :relinked : :recompiled
    end

    def replay
      @worker.close
      raise EditCheckpoints::Invalid unless @added.empty?
      @revision = nil
      @checkpoints.start(@changes)
      @stages.clear
      :reanalyze
    end

    def start_worker?
      @changes.empty?
    end

    private

    def inputs
      files = @pipeline.app_dependencies(plan:@image.fetch('plan')) + @early_files.to_a +
        @stages.values.flat_map { |row| row.fetch('files') }
      @options.fetch('host_services', []).each do |service|
        files.concat(service.values_at('wit', 'adapter').map { |file| File.expand_path(file) })
      end
      @options.fetch('d1_migrations', {}).each_value do |dir|
        files.concat(Dir[File.expand_path(File.join(dir, '*.sql'))])
      end
      files.uniq.sort.to_h { |path| [path, digest(path)] }
    end

    def digest(path)
      Digest::SHA256.file(path).hexdigest if File.file?(path)
    end

    def records(bytes, path)
      rows = JSON.parse(JSON.generate(ChiburuPrototype::RiteLite.new(bytes).records))
      # A single mrbc unit has one source. Normalize the temporary
      # lowerer filename just as RiteBundle does when linking the Box.
      rows.each do |row|
        row['source_location'][0] = path if row['source_location']
        row.fetch('debug_source_maps', []).each { |map| map['file'] = path }
      end
    end

    def edited_unit(unit)
      @image.fetch('session').edited_unit(unit)
    rescue ArgumentError => error
      raise SyntaxFailure, error.message
    end

    LOCATION = %w[source_location debug_source_maps].freeze

    # A new line inside a method can move instructions in the surrounding
    # class body without changing their bytecode. Preserve locations that
    # were actually observed during initialization.
    def stable_lines?(id, old, row)
      return true unless @lines.key?(id)
      before, after = [old, row].map do |body|
        body.fetch('debug_source_maps', []).flat_map { |map| map.fetch('points') }
      end
      before.all? do |pc, line|
        !@lines[id].include?(line) || after.reverse_each.find { |at, _| at <= pc }&.last == line
      end
    end

    def update_unit(path, values, changes, modified, functions)
      unit, before = @units.fetch(path)
      bytes = edited_unit(unit) or return false
      after = records(bytes, path)
      # A new block in an unexecuted method moves the following records
      # in mrbc preorder. Match lexical children instead of file offsets.
      work = [[before.first, after.first]]
      until work.empty?
        old, row = work.pop
        if old['children'].size == row['children'].size
          old['children'].zip(row['children']) { |a, b| work << [before.fetch(a), after.fetch(b)] }
          row = row.merge('id'=>old['id'], 'children'=>old['children'])
        else
          return false unless unit.fetch('regexp_literal_encoding_sites', []).empty?
          return false if entered_subtree?(before, old, @roots.fetch(path))
          return false unless outer_slots(before, old) == outer_slots(after, row)
          # Keep the method ID stable. Its private descendants are linked
          # after the initialized program and have no captured identities.
          id = @roots.fetch(path) + old['id']
          return false unless same_parameters?(old, row)
          modified.add(id)
          children = row['children'].map { |child| add_block(after, child) }
          changes[id] = row.merge('id'=>id, 'children'=>children)
          next
        end
        next if old.except('position') == row.except('position')
        id = @roots.fetch(path) + row.fetch('id')
        return false if @definitions.include?(id) && old['source_location'] != row['source_location']
        if old.except('position', *LOCATION) == row.except('position', *LOCATION)
          return false unless stable_lines?(id, old, row)
          changes[id] = EditCheckpoints::Location.new(row.slice(*LOCATION))
          next
        end
        return false if @observed.include?(id)
        return false unless outer_slots(before, old, descend: false) == outer_slots(after, row, descend: false)
        return false unless same_parameters?(old, row)
        modified.add(id)
        next if update_slots(id, old, row, values, changes, functions)
        return false unless old['children'] == row['children']
        return false if unit.fetch('regexp_literal_encoding_sites', []).any? { |site| row['symbols'].include?(site.fetch('synthetic_name')) }
        @prefixes[id] = common_prefix(old, row)
        changes[id] = row.merge('id'=>id, 'children'=>row.fetch('children').map { |child| @roots.fetch(path) + child })
      end
      true
    end

    # An enclosing activation may already have discarded an uncaptured
    # local at the saved call site. New captures inside a replacement
    # subtree are safe, but its interface to older frames must be stable.
    def outer_slots(records, row, depth = 0, descend: true)
      slots = Set.new
      row['instructions'].each do |ins|
        _, slot, level = ins['args']
        case ins['op']
        when 'GETUPVAR', 'SETUPVAR'
          slots.add([ins['op'], slot, level - depth]) if level >= depth
        when 'ARGARY', 'BLKPUSH'
          slots.add([ins['op'], slot >> 4, (slot & 15) - depth]) if (slot & 15) > depth
        end
      end
      if descend
        row['children'].each { |i| slots.merge(outer_slots(records, records.fetch(i), depth + 1)) }
      end
      slots
    end

    def entered_subtree?(records, row, root)
      id = root + row['id']
      @observed.include?(id) || @definitions.include?(id) ||
        row['children'].any? { |child| entered_subtree?(records, records.fetch(child), root) }
    end

    def add_block(records, index)
      raw = records.fetch(index)
      id = @next_record + @new_records.length
      row = raw.merge('id'=>id)
      @new_records << row
      row['children'] = raw['children'].map { |child| add_block(records, child) }
      id
    end

    def same_parameters?(old, row)
      first, second = [old, row].map { |r| r['instructions'].first }
      return true unless first['op'] == 'ENTER' || second['op'] == 'ENTER'
      return false unless first == second
      # Argument names are discoverable via Method#parameters.
      spec = first['args'].first
      arity = (spec >> 18 & 31) + (spec >> 13 & 31) + (spec >> 12 & 1) +
        (spec >> 7 & 31) + (spec >> 2 & 31) + (spec >> 1 & 1) + (spec & 1)
      Array(old['local_names']).take(arity) == Array(row['local_names']).take(arity)
    end

    # Compare the mrbc input to the edit instrumentation. An identical
    # instruction can name a different method or a different literal.
    def common_prefix(old, row)
      return 0 unless old['nlocals'] == row['nlocals'] && old['children'].empty?
      return 0 if old.fetch('debug_source_maps', []).size > 1 || row.fetch('debug_source_maps', []).size > 1
      locations = [old, row].map { |r| r.dig('debug_source_maps', 0, 'points') || [] }
      old['instructions'].each_with_index do |ins, i|
        return i unless row['instructions'][i] == ins
        op, index = ins['op'], ins['args'][1]
        if EditPredicates::SYMBOL.include?(op)
          return i unless old['symbols'][index] == row['symbols'][index]
        elsif %w[STRING SYMBOL LOADL].include?(op)
          return i unless old['pool'][index] == row['pool'][index]
        elsif %w[CLASS MODULE ALIAS UNDEF DEF TDEF SDEF].include?(op)
          return i
        end
        lines = locations.map { |points| points.reverse_each.find { |pc, _| pc <= ins['pc'] }&.last }
        return i unless lines.first == lines.last
      end
      old['instructions'].size
    end

    def update_slots(id, old, row, values, changes, functions)
      row = @regions.update(id, old, row, functions) or return false
      shape = %w[pool position instructions symbols]
      return false unless old.except(*shape) == row.except(*shape)
      return false unless old['symbols'].size == row['symbols'].size
      # With --no-optimize, mrbc leaves even comparisons as SENDs
      # and only changes their symbol-table entries.
      old['symbols'].zip(row['symbols']).each_with_index do |(a,b), index|
        next if a == b
        return false unless OPERATORS.include?(a) && OPERATORS.include?(b)
        (changes[id] ||= []) << ['symbols', index, a, b]
      end
      return false unless old['pool'].size == row['pool'].size
      old['pool'].zip(row['pool']).each_with_index do |(a,b), index|
        next if a == b
        slot = @parameters.slot(id, index)
        return false unless a.except('bytes') == b.except('bytes') && b['bytes']
        text = [b['bytes']].pack('H*').force_encoding('UTF-8')
        return false unless text.valid_encoding?
        if slot
          values[slot] = text
        else
          # A literal needed for specialization (for example a lookup
          # key) remains concrete. Replace it before analysis, never
          # in the optimized module.
          (changes[id] ||= []) << ['pool', index, a, b]
        end
      end
      return false unless old['instructions'].size == row['instructions'].size
      old['instructions'].zip(row['instructions']).each_with_index do |(a,b), index|
        next if a == b
        return false unless local_edit?(a, b)
        if (slot = @parameters.slot(id, :immediate, index))
          values[slot] = TextParameters.immediate(b).to_s
        else
          (changes[id] ||= []) << ['instructions', index, a, b]
        end
      end
      true
    end

    # These operations have no effect on closure layout, source queries,
    # member declarations or the initial set of required files.
    def local_edit?(a,b)
      return false unless a['pc'] == b['pc'] && a['args'].first == b['args'].first
      return true if a['op'] == b['op'] && %w[LOADI8 LOADI16 LOADI32 LOADINEG ADDI SUBI].include?(a['op'])
      a['args'] == b['args'] && [%w[LOADT LOADF LOADNIL], %w[LT LE GT GE EQ], %w[ADD SUB MUL DIV],
        %w[LOADI_0 LOADI_1 LOADI_2 LOADI_3 LOADI_4 LOADI_5 LOADI_6 LOADI_7 LOADI__1]].any? do |group|
        group.include?(a['op']) && group.include?(b['op'])
      end
    end

    def write(directory, values, functions)
      wasm = @linker.link(values, functions)
      report = @report.merge('incremental'=>true, 'wasm_bytes'=>wasm.bytesize,
        'wasm_sha256'=>Digest::SHA256.hexdigest(wasm), 'initial_bytes'=>wasm.bytesize + @report.fetch('js_bytes'))
      Pipeline.write(File.join(directory,'app.wasm'), wasm)
      Pipeline.write(File.join(directory,'release.json'), JSON.pretty_generate(report)+"\n")
    end
  end
end
