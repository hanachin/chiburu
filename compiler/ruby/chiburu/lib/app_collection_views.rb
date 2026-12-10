# frozen_string_literal: true
module ChiburuPrototype
  # Receiver-bound analysis locations. These IDs are neither Ruby objects nor
  # physical arena addresses. A local alias keeps its original field-load view.
  module AppCollectionViews
    VIEW_ID_START = -1_000_000
    VIEW_ID_LIMIT = -2_000_000

    def app_collection_view(record, receiver_register, pc, data)
      ids = data.fetch('physical_object_ids').uniq
      return nil if ids.empty? || !ids.any? { |id| @object_by_id.fetch(id)['allocation_many'] }
      owner = data.fetch('owner_virtual_self')
      origin = app_reference_definition(record, receiver_register, pc)
      return nil unless origin && %w[GETIV INSTANCEGETIV].include?(origin['op'])
      source_pc = origin.fetch('pc')
      field = origin['instance_ivar'] ? origin['instance_ivar'].fetch('name') : symbol(record, origin.fetch('args')[1])
      raise Unsupported, 'collection view field proof disagrees with source read' if data['field'] && data['field'] != field
      raise Unsupported, 'collection view kind unsupported' unless %w[Array.slot Hash.entry].include?(data.fetch('kind'))
      list = instructions(record)
      prefix = list.select { |operation| operation.fetch('pc') < source_pc }
      writes = prefix.select do |operation|
        next false unless %w[SETIV INSTANCESETIV].include?(operation['op'])
        name = operation['instance_ivar'] ? operation['instance_ivar'].fetch('name') : symbol(record, operation.fetch('args')[1])
        name == field
      end
      write = writes.last
      rhs = write && app_reference_definition(record, write.fetch('args')[0], write.fetch('pc'))
      allocation = rhs && rhs['app_collection_site']
      version = write ? ['field-write', write.fetch('pc'), rhs && rhs.fetch('pc')] : ['entry-field']
      # A linear scan cannot prove a reached write across a control merge.
      branches = prefix.select { |operation| %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(operation['op']) }.map { |operation| operation.fetch('pc') }
      calls = prefix.select do |operation|
        %w[SEND SEND0 SENDB SSEND SSEND0 SSENDB BLKCALL].include?(operation['op']) && (!write || operation.fetch('pc') > write.fetch('pc'))
      end.map { |operation| { 'irep' => record.fetch('id'), 'pc' => operation.fetch('pc'), 'op' => operation.fetch('op') } }
      @app_collection_views ||= {}
      @app_collection_view_sites ||= {}
      key = [record.fetch('id'), source_pc, owner, field, version, data.fetch('kind')]
      if @app_collection_view_sites.key?(key)
        existing = @app_collection_view_sites.fetch(key)
        existing['physical_object_ids'] |= ids
        unless existing['physical_object_ids'].all? { |oid| @object_by_id.fetch(oid)['allocation_many'] }
          existing['must_alias'] = false
          existing['binding_status'] = 'unresolved'
          existing['unresolved_reasons'] |= ['mixed saved/allocation physical candidates']
        end
        return existing
      end
      id = VIEW_ID_START - @app_collection_views.length
      raise Unsupported, 'collection view analysis namespace exhausted' if id <= VIEW_ID_LIMIT
      raise Unsupported, 'collection view analysis namespace collision' if @object_by_id.key?(id) || (@app_virtual_receivers && @app_virtual_receivers.key?(id)) || @app_collection_views.key?(id)
      unresolved = []
      unresolved << 'control-merge requires reached-definition proof' unless branches.empty?
      unresolved << 'field RHS is not a proven collection allocation' if write && !allocation
      unresolved << 'mixed saved/allocation physical candidates' unless ids.all? { |oid| @object_by_id.fetch(oid)['allocation_many'] }
      descriptor = { 'id' => id, 'kind' => data.fetch('kind'), 'owner_virtual_self' => owner,
                     'field' => field, 'source_getiv_pc' => source_pc,
                     'version' => version, 'physical_object_ids' => ids,
                     'runtime_identity' => false, 'shape_identity_only' => true,
                     'definition_provenance' => { 'irep' => record.fetch('id'), 'read_pc' => source_pc,
                       'write_pc' => write && write.fetch('pc'), 'rhs_pc' => rhs && rhs.fetch('pc') },
                     'may_rebind_calls' => calls, 'control_merge_pcs' => branches,
                     'must_alias' => unresolved.empty?, 'unresolved_reasons' => unresolved,
                     'binding_status' => unresolved.empty? ? (calls.empty? ? 'proven-origin' : 'requires-current-call-facts') : 'unresolved',
                     'must_alias_proof' => { 'kind' => 'captured-field-load-definition', 'irep' => record.fetch('id'), 'pc' => source_pc,
                       'local_alias' => 'MOVE keeps original GETIV definition; later field SETIV does not retarget this view',
                       'requires_current_heap_capture' => true } }
      if write
        descriptor['allocation_site_binding'] = allocation.fetch('site_id') if allocation
      else
        descriptor['entry_binding'] = { 'field' => field, 'owner_virtual_self' => owner,
                                        'capture' => 'Instance.ivar points_to at reached field-load/call entry' }
      end
      # Calls are only potential rebinds; purity/Outcome proof is a main-owner
      # responsibility. Never silently turn them into an unconditional alias.
      descriptor['must_alias'] = false unless calls.empty?
      @app_collection_views[id] = descriptor
      @app_collection_view_sites[key] = descriptor
    end
  end
end
