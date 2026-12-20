# frozen_string_literal: true
require 'json'
require 'digest'
require_relative 'analysis_fact'
require_relative 'rbs_type_contracts'

module ChiburuPrototype
  # A typed relation ledger. Tokens identify allocation/context groups, not
  # nominal classes. This layer has no authority to remove dispatch targets.
  # A consumer must account for all roots, aliases, writes and runtime effects.
  class TypedCallRelations
    API = %w[send __send__ public_send].freeze
    MAX_ALLOCATION_GROUPS = 128
    attr_reader :bindings

    def initialize(snapshot, type_contracts: RbsTypeContracts.builtin)
      @type_sources = type_contracts.sources
      records = snapshot.fetch('ireps')
      raise ArgumentError, 'duplicate IREP ids' unless records.map { |r| r.fetch('id') }.uniq.length == records.length
      @records = records.to_h { |r| [r.fetch('id'), r] }
      @heap = {}
      @bindings = deep_freeze(discover(snapshot.fetch('methods', {}), type_contracts))
    end

    def inventory
      {'schema'=>'typed-call-relations-v2', 'type_sources'=>@type_sources, 'bindings'=>bindings,
        'allocation_groups'=>@heap.map do |(owner, token), fields|
          {'owner'=>owner, 'allocation'=>token,
            'origin'=>@origins && @origins[[owner, token]],
            'fields'=>fields.to_h do |field, value|
              invalidation = @global_invalidations && @global_invalidations[[owner, field]]
              [field, (invalidation ? value.join(invalidation) : value).manifest]
            end}
        end,
        'global_field_invalidations'=>(@global_invalidations || {}).map do |(owner, field), value|
          {'owner'=>owner, 'field'=>field, 'fact'=>value.manifest}
        end,
        'allocation_group_overflow_count'=>@allocation_group_overflow_count || 0,
        'scope'=>'source-shaped relations; allocation inputs and global mutation coverage are separate obligations',
        'selection_authorized'=>false, 'retention_authorized'=>false}
    end

    # A missing argument is unknown, never an absent field or an empty type.
    # Repeated seeds weakly join: an allocation site can execute many times.
    def initialize_fields(owner:, allocation:, arguments:, origin: nil)
      raise ArgumentError, 'allocation token required' unless allocation.is_a?(String) && !allocation.empty?
      binding = bindings.fetch(owner)
      raise ArgumentError, 'constructor relation unbound' unless binding['constructor']['bound']
      stores = binding.fetch('constructor').fetch('stores')
      unless @heap.key?([owner, allocation]) || @heap.length < MAX_ALLOCATION_GROUPS
        @allocation_group_overflow_count = (@allocation_group_overflow_count || 0) + 1
        stores.each do |store|
          invalidate_all(owner:owner, field:store.fetch('field'), cause:'allocation-group-budget-exceeded')
        end
        return {}.freeze
      end
      @origins ||= {}
      @origins[[owner, allocation]] ||= origin && deep_freeze(JSON.parse(JSON.generate(origin)))
      fields = (@heap[[owner, allocation]] ||= {})
      stores.each do |store|
        input = arguments[store.fetch('argument_index')]
        input = AnalysisFact.unknown('missing-constructor-argument') unless input.is_a?(AnalysisFact)
        key = store.fetch('field')
        fields[key] = fields.key?(key) ? fields[key].join(input) : input
      end
      fields.dup.freeze
    end

    def invalidate(owner:, allocation:, field:, cause:)
      fields = (@heap[[owner, allocation]] ||= {})
      value = fields.fetch(field) { AnalysisFact.unknown('unseeded-field') }
      fields[field] = value.join(AnalysisFact.unknown(cause))
    end

    # Unknown aliases/writers can affect every current and future allocation.
    def invalidate_all(owner:, field:, cause:)
      @global_invalidations ||= {}
      key = [owner, field]
      value = AnalysisFact.unknown(cause)
      @global_invalidations[key] = @global_invalidations.key?(key) ? @global_invalidations[key].join(value) : value
    end

    def forward(owner:, allocation:, site:, selector:, arguments:, block:)
      binding = bindings.fetch(owner)
      row = binding.fetch('forwards').find { |r| r['site'] == site && r['bound'] }
      raise ArgumentError, 'forwarding relation unbound' unless row
      receiver = @heap.fetch([owner, allocation], {}).fetch(row.fetch('receiver_field')) do
        AnalysisFact.unknown('missing-allocation-constructor-input')
      end
      invalidation = @global_invalidations && @global_invalidations[[owner, row.fetch('receiver_field')]]
      receiver = receiver.join(invalidation) if invalidation
      {'owner'=>owner, 'allocation'=>allocation, 'site'=>site.dup,
        'receiver'=>receiver,
        'selector'=>fact(selector, 'unknown-selector'),
        'arguments'=>fact(arguments, 'unknown-forwarded-arguments'),
        'block'=>fact(block, 'unknown-forwarded-block'),
        'runtime_and_world_binding_required'=>true,
        'selection_authorized'=>false, 'retention_authorized'=>false}
    end

    private

    def deep_freeze(value)
      value.each { |k, v| deep_freeze(k); deep_freeze(v) } if value.is_a?(Hash)
      value.each { |v| deep_freeze(v) } if value.is_a?(Array)
      value.freeze
    end

    def fact(value, cause)
      value.is_a?(AnalysisFact) ? value : AnalysisFact.unknown(cause)
    end

    # Join two independent flows on the same field of the same owner.
    # RBS can name a type variable, but it cannot establish either flow.
    def discover(methods, types)
      methods.each_with_object({}) do |(mapping, id), bindings|
        next unless mapping.is_a?(String) && mapping.end_with?('#method_missing')
        owner = mapping.delete_suffix('#method_missing')
        constructor = @records[methods["#{owner}#initialize"]]
        dispatch = @records[id]
        next unless constructor && dispatch
        sources = constructor_sources(constructor)
        next if sources.empty?
        sites = forwarding_sites(dispatch).select { |field, _| sources.key?(field) }
        next if sites.empty?

        stores = sites.map(&:first).uniq.map do |field|
          index = sources.fetch(field)
          parameter = types.field_parameter(owner, field, 'initialize', index)
          {'field'=>field, 'argument_index'=>index,
            'type'=>parameter ? parameter.fetch('type') : "argument[#{index}]"}
        end
        by_field = stores.to_h { |store| [store['field'], store] }
        fingerprint = digest(dispatch)
        forwards = sites.map do |field, site|
          store = by_field.fetch(field)
          {'bound'=>true, 'site'=>site, 'receiver_field'=>field,
            'receiver_type'=>store['type'], 'irep_sha256'=>fingerprint}
        end
        bindings[owner] = {
          'constructor'=>{'bound'=>true, 'irep'=>constructor['id'],
            'irep_sha256'=>digest(constructor), 'stores'=>stores},
          'forwards'=>forwards,
          'all_allocation_inputs_complete'=>false, 'all_field_writes_complete'=>false,
          'selection_authorized'=>false, 'retention_authorized'=>false}
      end
    end

    def digest(record)
      Digest::SHA256.hexdigest(JSON.generate(record.slice('id', 'nregs', 'instructions', 'symbols', 'children', 'catch_handlers')))
    end

    # Only a straight-line constructor with no calls can establish a direct
    # positional argument identity here. Ignore unrelated flag/block stores.
    def constructor_sources(r)
      ins = r.fetch('instructions')
      return {} unless %w[RETURN RETSELF RETNIL RETTRUE RETFALSE].include?(ins.last&.fetch('op')) &&
        r.fetch('children', []).empty? && r.fetch('catch_handlers', []).empty? && ins.first['op'] == 'ENTER'
      required = (ins.first.fetch('args').first >> 18) & 31
      regs = (1..required).to_h { |n| [n, n - 1] }
      fields = {}
      ins[1...-1].each do |i|
        a, b = i.fetch('args')
        case i['op']
        when 'MOVE' then regs[a] = regs[b]
        when 'SETIV'
          field = r.fetch('symbols').fetch(b)
          return {} unless field.is_a?(String) && field.start_with?('@')
          fields[field] = regs[a]
        when 'LOADNIL', 'LOADFALSE', 'LOADTRUE', 'LOADSYM' then regs.delete(a)
        when 'NOP' then nil
        else return {}
        end
      end
      fields.compact
    rescue KeyError, IndexError, TypeError, NoMethodError
      {}
    end

    def forwarding_sites(r)
      ins = r.fetch('instructions')
      return [] unless r.fetch('children', []).empty? && ins.first&.fetch('op') == 'ENTER' &&
        ins.first.fetch('args') == [266241] # one required, rest, block
      # A copy of the rest array can mutate the original. Accept only the
      # temporary consumed immediately by the splat. A field write here
      # could also replace the receiver saved by the constructor.
      return [] if ins.any? { |i| i['op'] == 'SETIV' }
      ins.each_cons(2) do |move, use|
        next unless move['op'] == 'MOVE' && move['args'][1] == 2
        return [] unless use['op'] == 'ARYCAT' && use['args'] == [move['args'][0] - 1]
      end
      entry = {1=>:selector, 2=>:rest, 3=>:block}
      prefix = 1
      while ins[prefix] && ins[prefix]['op'] == 'MOVE'
        a, b = ins[prefix]['args']; entry[a] = entry[b]; prefix += 1
      end
      ins.drop(prefix).each do |i|
        # Jumps have no destination register. In particular a JMP +2
        # after a send leaves the rest parameter in register 2 intact.
        next if %w[JMP JMPIF JMPNOT JMPNIL JMPUW NOP].include?(i['op'])
        entry.delete(i.fetch('args').first)
      end
      return [] unless entry[1] == :selector && entry[2] == :rest
      incoming_targets = ins.each_with_index.filter_map do |i, index|
        ins[index + 1]['pc'] + i['args'].last if %w[JMP JMPIF JMPNOT JMPNIL JMPUW].include?(i['op']) && ins[index + 1]
      end + r.fetch('catch_handlers', []).map { |h| h['target'] }
      ins.each_cons(7).filter_map do |chunk|
        get, move_name, array, move_rest, cat, move_block, call = chunk
        a, field = get['args']
        next unless get['op'] == 'GETIV' && field.is_a?(Integer) && field >= 0 &&
          move_name['op'] == 'MOVE' && move_name['args'] == [a + 1, 1] &&
          array['op'] == 'ARRAY' && array['args'] == [a + 1, 1] &&
          move_rest['op'] == 'MOVE' && move_rest['args'] == [a + 2, 2] &&
          cat['op'] == 'ARYCAT' && cat['args'] == [a + 1] &&
          move_block['op'] == 'MOVE' && move_block['args'][0] == a + 2 && entry[move_block['args'][1]] == :block &&
          call['op'] == 'SENDB' && call['args'][0] == a && call['args'][2] == 15 &&
          call['args'][1].is_a?(Integer) && call['args'][1] >= 0 && API.include?(r['symbols'][call['args'][1]])
        next if incoming_targets.any? { |pc| pc > get['pc'] && pc <= call['pc'] }
        [r.fetch('symbols').fetch(field), {'irep'=>r['id'], 'pc'=>call['pc'], 'op'=>call['op']}]
      end
    rescue KeyError, IndexError, TypeError, NoMethodError
      []
    end
  end
end
