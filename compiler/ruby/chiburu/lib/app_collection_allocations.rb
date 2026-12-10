# frozen_string_literal: true
require_relative 'app_keyword_entry'
module ChiburuPrototype
  # Analysis-only allocation sites. Placeholder contents describe storage kind,
  # never runtime contents or nil element facts. Creation transfer owns facts.
  module AppCollectionAllocations
    SITE_ID_START = 3_000_000
    SITE_ID_LIMIT = 4_000_000

    def initialize_app_collection_allocations!
      @app_collection_allocations = {}
      @app_collection_allocation_sites = {}
    end

    def app_collection_allocation_site(record, ins)
      op = ins['op']; a, b, c = ins.fetch('args')
      element_registers = nil; pair_registers = nil
      case op
      when 'ARRAY'
        app_collection_register_span!(a, b)
        kind = 'Array'; element_registers = (a...(a + b)).to_a
      when 'ARRAY2'
        app_collection_register_span!(b, c)
        kind = 'Array'; element_registers = (b...(b + c)).to_a
      when 'HASH'
        app_collection_register_span!(a, b)
        kind = 'Hash'; pair_registers = b.times.map { |index| [a + index * 2, a + index * 2 + 1] }
      when 'SEND', 'SEND0'
        return nil unless symbol(record, b) == 'new'
        if op == 'SEND'
          return nil unless c.is_a?(Integer) && c >= 0
          call = AppKeywordEntry.decode_call(c)
          return nil unless c == 0 && call[:positional_count].zero? && call[:keyword_count].zero?
        end
        source = app_reference_definition(record, a, ins.fetch('pc'))
        return nil unless source && source['op'] == 'GETCONST'
        kind = symbol(record, source.fetch('args')[1])
        return nil unless %w[Array Hash].include?(kind)
        kind == 'Array' ? element_registers = [] : pair_registers = []
      else return nil
      end
      initialize_app_collection_allocations! unless @app_collection_allocation_sites
      key = [record.fetch('id'), ins.fetch('pc')]
      return @app_collection_allocation_sites.fetch(key) if @app_collection_allocation_sites.key?(key)
      oid = SITE_ID_START + @app_collection_allocation_sites.length
      raise Unsupported, 'Collection analysis site namespace exhausted' if oid >= SITE_ID_LIMIT
      raise Unsupported, 'Collection analysis site collides with object registry' if @object_by_id.key?(oid)
      many = app_collection_site_many?(record, ins)
      object = { 'id' => oid, 'kind' => kind, 'class' => kind, 'frozen' => false,
                 'allocation_site' => key, 'allocation_many' => many,
                 'shape_identity_only' => true, 'heap_initial' => 'unallocated bottom' }
      if kind == 'Array'
        object['elements'] = []
      else
        object.merge!('entries' => [], 'default' => nil, 'default_proc' => nil,
                      'default_mode' => 'value', 'compare_by_identity' => false)
      end
      descriptor = { 'site_id' => oid, 'analysis_identity' => { 'kind' => "#{kind}Allocation", 'site' => key },
                     'kind' => kind, 'cardinality' => many ? 'many' : 'one',
                     'source_irep' => record.fetch('id'), 'pc' => ins.fetch('pc'),
                     'shape_identity_only' => true, 'heap_initial' => 'unallocated bottom', 'object' => object }
      descriptor['element_registers'] = element_registers if element_registers
      descriptor['pair_registers'] = pair_registers if pair_registers
      @app_collection_allocations[oid] = object
      @object_by_id[oid] = object
      @app_collection_allocation_sites[key] = descriptor
    end

    def app_collection_register_span!(first, count)
      raise Unsupported, 'Collection allocation register span invalid' unless first.is_a?(Integer) && first >= 0 && count.is_a?(Integer) && count >= 0
    end

    def app_collection_site_many?(record, ins)
      return true unless record.fetch('id') == @methods.fetch('App#call')
      list = instructions(record)
      list.each_with_index.any? do |branch, index|
        next false unless %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(branch['op']) && branch.fetch('pc') >= ins.fetch('pc')
        next_pc = list[index + 1]&.fetch('pc') || record.fetch('ilen')
        jump_target(branch, next_pc) <= ins.fetch('pc')
      end
    end
  end
end
