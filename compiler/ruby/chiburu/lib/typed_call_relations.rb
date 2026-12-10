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
    PATH = File.join(__dir__, 'typed_call_relations.json')
    API = %w[send __send__ public_send].freeze
    MAX_ALLOCATION_GROUPS = 128
    attr_reader :bindings

    def initialize(snapshot, policy: JSON.parse(File.read(PATH)), type_contracts: RbsTypeContracts.builtin)
      policy = JSON.parse(JSON.generate(policy))
      policy = expand_rbs_types(policy, type_contracts)
      validate_policy!(policy)
      deep_freeze(policy)
      @snapshot = snapshot
      records = snapshot.fetch('ireps')
      raise ArgumentError, 'duplicate IREP ids' unless records.map { |r| r.fetch('id') }.uniq.length == records.length
      @records = records.to_h { |r| [r.fetch('id'), r] }
      @heap = {}
      @contracts = policy.fetch('contracts').to_h { |c| [c.fetch('owner'), c] }
      @bindings = deep_freeze(@contracts.transform_values { |c| bind_contract(c) })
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
      c = @contracts.fetch(owner)
      unless @heap.key?([owner, allocation]) || @heap.length < MAX_ALLOCATION_GROUPS
        @allocation_group_overflow_count = (@allocation_group_overflow_count || 0) + 1
        c.fetch('constructor').fetch('stores').each do |store|
          invalidate_all(owner:owner, field:store.fetch('field'), cause:'allocation-group-budget-exceeded')
        end
        return {}.freeze
      end
      @origins ||= {}
      @origins[[owner, allocation]] ||= origin && deep_freeze(JSON.parse(JSON.generate(origin)))
      fields = (@heap[[owner, allocation]] ||= {})
      c.fetch('constructor').fetch('stores').each do |store|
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

    def expand_rbs_types(policy, types)
      raise ArgumentError, 'unsupported typed relation DSL' unless policy.is_a?(Hash) &&
        policy['schema'] == 'typed-call-relations-v2' && policy['contracts'].is_a?(Array)
      @type_sources = types.sources
      policy['contracts'].each do |c|
        raise ArgumentError, 'type declarations belong in RBS' if c.key?('type_parameters') ||
          c.fetch('constructor').fetch('stores').any? { |s| s.key?('type') } ||
          c.fetch('forwards').any? { |f| f.key?('receiver_type') }
        c.fetch('constructor').fetch('stores').each do |store|
          relation = types.field_parameter(c['owner'], store['field'], c['constructor']['method'], store['argument_index'])
          raise ArgumentError, 'RBS field and constructor parameter do not agree' unless relation
          c['type_parameters'] = relation['type_parameters']
          store['type'] = relation['type']
        end
        c.fetch('forwards').each do |forward|
          field = c['constructor']['stores'].find { |s| s['field'] == forward['receiver_field'] }
          raise ArgumentError, 'forward field is not stored' unless field
          forward['receiver_type'] = field['type']
        end
      end
      policy
    end

    def validate_policy!(policy)
      raise ArgumentError, 'unsupported typed relation DSL' unless policy.is_a?(Hash) &&
        policy['schema'] == 'typed-call-relations-v2' && policy['contracts'].is_a?(Array)
      owners = []
      policy['contracts'].each do |c|
        owner = c.fetch('owner'); types = c.fetch('type_parameters')
        raise ArgumentError, 'invalid owner or type parameters' unless owner.is_a?(String) && !owner.empty? &&
          types.is_a?(Array) && !types.empty? && types.uniq == types && types.all? { |t| t.is_a?(String) && t.match?(/\A[A-Z]\w*\z/) }
        owners << owner
        constructor = c.fetch('constructor')
        raise ArgumentError, 'unsupported constructor' unless constructor['method'] == 'initialize'
        stores = constructor.fetch('stores')
        raise ArgumentError, 'invalid stores' unless stores.is_a?(Array) && !stores.empty? &&
          stores.map { |s| s['field'] }.uniq.length == stores.length && stores.all? do |s|
            s['field'].is_a?(String) && s['field'].match?(/\A@\w+\z/) && types.include?(s['type']) &&
              s['argument_index'].is_a?(Integer) && s['argument_index'] >= 0
          end
        forwards = c.fetch('forwards')
        raise ArgumentError, 'invalid forwards' unless forwards.is_a?(Array) && !forwards.empty? && forwards.all? do |f|
          f['method'] == 'method_missing' && f['selector_argument'] == 0 &&
            f['arguments_from'] == 'positional_rest' && f['block_from'] == 'incoming.block' &&
            stores.any? { |s| s['field'] == f['receiver_field'] && s['type'] == f['receiver_type'] }
        end
      end
      raise ArgumentError, 'duplicate owner contracts' unless owners.uniq.length == owners.length
    end

    def record_for(owner, method)
      id = @snapshot.fetch('methods', {})["#{owner}##{method}"]
      @records[id]
    end

    def digest(record)
      # Bind executable structure, not temporary source paths or debug maps.
      Digest::SHA256.hexdigest(JSON.generate(record.slice('id', 'nregs', 'instructions', 'symbols', 'children', 'catch_handlers')))
    end

    def bind_contract(c)
      constructor = record_for(c['owner'], c.dig('constructor', 'method'))
      stores = c.fetch('constructor').fetch('stores')
      constructor_bound = constructor && constructor_stores?(constructor, stores)
      forwards = c.fetch('forwards').flat_map do |f|
        record = record_for(c['owner'], f['method'])
        sites = record ? forwarding_sites(record, f) : []
        if sites.empty?
          [{'bound'=>false, 'method'=>f['method'], 'receiver_field'=>f['receiver_field'],
            'reason'=>'unsupported forwarding shape or missing mapping'}]
        else
          sites.map { |site| {'bound'=>true, 'site'=>site, 'receiver_field'=>f['receiver_field'],
            'receiver_type'=>f['receiver_type'], 'irep_sha256'=>digest(record)} }
        end
      end
      {'constructor'=>{'bound'=>constructor_bound == true,
        'irep'=>constructor && constructor['id'], 'irep_sha256'=>constructor && digest(constructor),
        'reason'=>constructor_bound ? nil : 'unsupported constructor shape or missing mapping'},
        'forwards'=>forwards,
        'all_allocation_inputs_complete'=>false, 'all_field_writes_complete'=>false,
        'selection_authorized'=>false, 'retention_authorized'=>false}
    end

    def constructor_stores?(r, stores)
      ins = r.fetch('instructions')
      return false unless %w[RETURN RETSELF RETNIL RETTRUE RETFALSE].include?(ins.last && ins.last['op']) && r.fetch('children', []).empty? && r.fetch('catch_handlers', []).empty? && ins.first&.fetch('op') == 'ENTER'
      required = (ins.first.fetch('args').first >> 18) & 31
      regs = (1..required).to_h { |n| [n, n - 1] }
      found = {}
      ins.drop(1).each_with_index do |i, index|
        a, b = i.fetch('args')
        case i['op']
        when 'MOVE' then regs[a] = regs[b]
        when 'SETIV'
          field = r.fetch('symbols')[b]
          if (s = stores.find { |store| store['field'] == field })
            return false unless regs[a] == s['argument_index']
            found[field] = true
          end
        when 'LOADNIL', 'LOADFALSE', 'LOADTRUE', 'LOADSYM' then regs.delete(a)
        when 'RETURN', 'RETSELF', 'RETNIL', 'RETTRUE', 'RETFALSE'
          return false unless index == ins.length - 2
        when 'NOP' then nil
        else return false
        end
      end
      stores.all? { |s| found[s['field']] }
    rescue KeyError, TypeError, NoMethodError
      false
    end

    def forwarding_sites(r, f)
      ins = r.fetch('instructions')
      return [] unless r.fetch('children', []).empty? && ins.first&.fetch('op') == 'ENTER' &&
        ins.first.fetch('args') == [266241] # one required, rest, block
      entry = {1=>:selector, 2=>:rest, 3=>:block}
      prefix = 1
      while ins[prefix] && ins[prefix]['op'] == 'MOVE'
        a, b = ins[prefix]['args']; entry[a] = entry[b]; prefix += 1
      end
      ins.drop(prefix).each { |i| entry.delete(i.fetch('args').first) }
      return [] unless entry[1] == :selector && entry[2] == :rest
      incoming_targets = ins.each_with_index.filter_map do |i, index|
        ins[index + 1]['pc'] + i['args'].last if %w[JMP JMPIF JMPNOT JMPNIL JMPUW].include?(i['op']) && ins[index + 1]
      end + r.fetch('catch_handlers', []).map { |h| h['target'] }
      ins.each_cons(7).filter_map do |chunk|
        get, move_name, array, move_rest, cat, move_block, call = chunk
        a, field = get['args']
        next unless get['op'] == 'GETIV' && r['symbols'][field] == f['receiver_field'] &&
          move_name['op'] == 'MOVE' && move_name['args'] == [a + 1, 1] &&
          array['op'] == 'ARRAY' && array['args'] == [a + 1, 1] &&
          move_rest['op'] == 'MOVE' && move_rest['args'] == [a + 2, 2] &&
          cat['op'] == 'ARYCAT' && cat['args'] == [a + 1] &&
          move_block['op'] == 'MOVE' && move_block['args'][0] == a + 2 && entry[move_block['args'][1]] == :block &&
          call['op'] == 'SENDB' && call['args'][0] == a && call['args'][2] == 15 && API.include?(r['symbols'][call['args'][1]])
        next if incoming_targets.any? { |pc| pc > get['pc'] && pc <= call['pc'] }
        {'irep'=>r['id'], 'pc'=>call['pc'], 'op'=>call['op']}
      end
    rescue KeyError, TypeError, NoMethodError
      []
    end
  end
end
