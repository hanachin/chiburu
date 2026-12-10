# frozen_string_literal: true
require_relative 'native_clone_receiver_flow'
require_relative 'opcode_register_effects'
require_relative 'rbs_type_contracts'
require_relative 'native_call_frame_effects'
require_relative 'rbs_instance_return_types'
require_relative 'rbs_generic_bindings'

module ChiburuPrototype
  # Trusted field types constrain values, never effects or lookup winners.
  # Every handler starts with TOP registers; GETIV can read the invariant anew.
  class RbsFieldReceiverFlow
    Result = Struct.new(:send_sites, :world_epoch, :complete, :fallback_reason, keyword_init: true) do
      def complete? = complete == true
    end

    def initialize(snapshot, type_contracts:)
      @contracts = type_contracts
      @returns = RbsInstanceReturnTypes.new(snapshot, types: type_contracts)
      @classes = snapshot.fetch('classes', {})
      @generic = RbsGenericBindings.new(type_contracts, classes: @classes)
      @context = ReceiverDispatchContext.new(snapshot)
      @cfg = CallableBodyClosure.new(snapshot)
      @operands = ConstructorReceiverFlow.new(snapshot)
      generator = File.read(File.join(__dir__, 'generic_generator.rb'))
      @source_supported = generator.include?(%q{when 'GETIV' then put(a,"(i64.load offset=32 (i32.add (i32.wrap_i64 (local.get $self)) (i32.mul #{b} (i32.const 8))))")})
    end

    def analyze(record, self_context:, runtime_bound:, world_epoch:, call_frames_bound: false)
      denied = ->(reason) { Result.new(send_sites: [], world_epoch: world_epoch, complete: false, fallback_reason: reason).freeze }
      return denied.call('RBS field source/world gate denied') unless runtime_bound && @source_supported
      return denied.call('RBS field self domain unsupported') unless ordinary_domain?(self_context)
      return denied.call('RBS field record malformed') unless @cfg.send(:validate_record, record).nil?
      nregs = record['nregs']; instructions = record.fetch('instructions')
      return denied.call('RBS field register operands malformed') unless nregs.is_a?(Integer) && nregs.between?(1, 65_535) && instructions.all? do |i|
        !i.key?('core_fixed') && !i.key?('core_operation') &&
          @operands.send(:valid_register_operands?, record, i['op'], i['args'], nregs) &&
          (!%w[JMPIF JMPNOT JMPNIL].include?(i['op']) || i['args'][0].between?(0, nregs - 1))
      end
      by_pc = instructions.each_with_index.to_h { |i, index| [i.fetch('pc'), index] }
      by_pc[record.fetch('ilen')] = instructions.length
      entries = ([0] + record.fetch('catch_handlers').map { |h| by_pc.fetch(h.fetch('target')) }).uniq
      states = entries.to_h { |index| [index, Array.new(nregs)] }
      queue = entries.dup; queued = entries.to_set; iterations = 0
      until queue.empty?
        index = queue.shift; queued.delete(index)
        next unless index < instructions.length
        return denied.call('RBS field worklist budget exceeded') if (iterations += 1) > 100_000
        i = instructions[index]; output = states.fetch(index).dup
        a, b = i['args']
        case i['op']
        when 'MOVE'
          output[a] = output[b]
        when 'GETIV'
          # The runtime uses frame self, not the mutable register-zero value.
          output.fill(nil)
          field = b.is_a?(Integer) && b >= 0 && record.fetch('symbols')[b]
          type = @contracts.field_type(self_context.anchor, field)
          value = @generic.field(self_context.instance_type, self_context.anchor, field)
          output[a] = @context.for_instance_type(value) || nominal_bound(type)
        when 'SEND', 'SEND0', 'SSEND', 'SSEND0'
          receiver = i['op']=='SSEND0' ? self_context : output[a]
          returned = if %w[SEND0 SSEND0].include?(i['op']) && record.fetch('children').empty?
            nominal_bound(@returns.zero_argument_return(receiver,record.fetch('symbols')[b]))
          end
          # The separate runtime proof bounds normal-return writes to the
          # outgoing call area. A child-free, unpublished frame cannot have
          # a callback overwrite an earlier reference slot. This preserves
          # the already-read reference, not the heap field's current value;
          # callbacks and lookup-world mutations are still explored.
          if call_frames_bound == true && NativeCallFrameEffects.reviewed? &&
              NativeCallFrameEffects.declaration['normal_write'] == 'destination_and_argument_area' &&
              record.fetch('children').empty? &&
              (%w[SEND0 SSEND0].include?(i['op']) || i['args'][2].between?(0, 14))
            output.each_index { |r| output[r] = nil if r >= a }
          else
            output.fill(nil)
          end
          output[a] = returned
        when 'ARRAY', 'HASH', 'ARYCAT', 'HASHCAT'
          # Source-bound handlers write at/above A. Their callbacks cannot
          # capture this child-free, unpublished caller frame. Preserve only
          # earlier physical references, never heap contents or effects.
          if call_frames_bound == true && NativeCallFrameEffects.reviewed? && record.fetch('children').empty?
            output.each_index { |r| output[r]=nil if r>=a }
          else
            output.fill(nil)
          end
        else
          effect = OpcodeRegisterEffects.describe(record, i)
          if effect.local_normal?
            effect.writes.each { |r| output[r] = nil }
          else
            # Includes calls, SETIV, child execution and unreviewed helpers.
            output.fill(nil)
          end
        end
        edges = @cfg.send(:successors, record, index, by_pc)
        return denied.call('RBS field successor malformed') if edges[:error]
        edges.fetch(:indices).each do |dest|
          next unless dest < instructions.length
          joined = states.key?(dest) ? states[dest].zip(output).map { |x, y| x == y ? x : nil } : output
          next if states[dest] == joined
          states[dest] = joined
          queue << dest if queued.add?(dest)
        end
      end
      sites = instructions.each_with_index.filter_map do |i, index|
        next unless %w[SEND SEND0 SENDB].include?(i['op'])
        bound = states[index]&.fetch(i['args'][0], nil)
        fact = bound ? NativeCloneReceiverFlow::Fact.owner(bound) : NativeCloneReceiverFlow::Fact.top('no trusted RBS field type reaches receiver')
        static = i['op'] == 'SEND0' || (i['args'][2] & 0xff) < 15
        {'site'=>{'irep'=>record['id'], 'pc'=>i['pc'], 'op'=>i['op']},
         'receiver_fact'=>fact, 'static_receiver_send'=>static,
         'argument_shape'=>static ? 'fixed_positional_no_block_or_keywords' : 'top',
         'rbs_receiver_reference'=>true,
         'rbs_field_origin'=>{'self_owner'=>self_context.anchor, 'sources'=>@contracts.sources},
         'normal_call_reference_preservation'=>call_frames_bound == true && record.fetch('children').empty?,
         'effects_proven'=>false}
      end
      Result.new(send_sites: sites.freeze, world_epoch: world_epoch, complete: true).freeze
    rescue StandardError, SystemStackError => error
      Result.new(send_sites: [], world_epoch: world_epoch, complete: false,
        fallback_reason: "RBS field flow failed closed: #{error.class}").freeze
    end

    private

    def ordinary_domain?(bound)
      return false unless bound.is_a?(ReceiverDispatchContext::Bound) && bound.kind == 'owner_ancestor'
      row = @classes[bound.anchor]
      return false unless row.is_a?(Hash) && row['module'] != true && !bound.anchor.start_with?('SingletonClass:')
      return false unless @context.metadata_complete? && @context.possible_lookup_owners(bound)
      # An Object/Module/Class bound may also describe a class-object self.
      %w[Class Module].none? { |name| @context.send(:owner_closure, name)&.include?(bound.anchor) }
    end

    def nominal_bound(type)
      # Start with absolute non-null nominal types only. Generic arguments do
      # not establish contents, identity, purity, or absence of subclasses.
      return unless type.is_a?(RBS::Types::ClassInstance) && type.name.namespace.absolute?
      name = type.name.to_s.delete_prefix('::')
      row = @classes[name]
      return unless row.is_a?(Hash) && row['module'] != true && !name.start_with?('SingletonClass:')
      @context.for_mapping("#{name}#_")
    end
  end
end
