# frozen_string_literal: true
require_relative 'block_argument_flow'
require_relative 'fresh_array_hashcat_name_flow'

module ChiburuPrototype
  # A deliberately linear proof for private *args/**kwargs/&block wrappers.
  # No names are inferred here. A caller may reuse its existing Array prefix
  # only across a source-bound empty Hash merge and a safe packed dispatch.
  module PrivateKeywordForwardingFlow
    REST = Object.new.freeze
    EMPTY = Object.new.freeze
    NIL = Object.new.freeze
    BLOCK = Object.new.freeze
    module_function
    def prove(snapshot:, record:, context:, ordinary_method_entry:, runtime_bound:, source_profile:, block_presence: nil)
      return {} unless runtime_bound == true && ordinary_method_entry == true &&
        context.is_a?(Hash) && context['keywords']=='none' &&
        FreshArrayHashcatNameFlow.valid_source_profile?(source_profile) &&
        NativeCallFrameEffects.unpublished_frame?(snapshot) &&
        record['children']==[] && record['catch_handlers']==[]
      cfg=CallableBodyClosure.new(snapshot); operands=BlockArgumentFlow.new(snapshot)
      return {} unless cfg.send(:validate_record,record).nil? &&
        operands.send(:validate_frame,record)[:valid] &&
        operands.send(:validate_operand_tables,record,reject_unmodeled_control_flow:true).nil?
      rows=record['instructions'];entry=rows.first
      return {} unless entry && entry['op']=='ENTER' &&
        ClosureValues::PositionalEntry.decode(entry['args'][0]).values_at(:required,:optional,:rest,:post,:keywords,:keyword_rest,:block,:no_block)==[0,0,1,0,0,1,1,0]
      return {} if rows.any? do |r|
        r.key?('core_fixed') || r.key?('core_operation') ||
          %w[GETUPVAR SETUPVAR].include?(r['op']) ||
          CallableBodyClosure::BRANCHES.include?(r['op']) ||
          (%w[RETURN RETSELF RETNIL RETTRUE RETFALSE RETURN_BLK BREAK STOP].include?(r['op']) && !r.equal?(rows.last))
      end
      state={}; merges=[]; calls=[]; presences={}
      rows.each_with_index do |row,index|
        a,b,c=row['args'];op=row['op']
        case op
        when 'ENTER'
          state={1=>REST,2=>EMPTY,3=>BLOCK}
        when 'MOVE'
          value=state[b];state.delete(a);state[a]=value if value
        when 'LOADNIL'
          state[a]=NIL
        when 'HASH'
          return {} unless b==0
          state[a]=EMPTY
        when 'ARYCAT'
          return {} unless [NIL,REST].include?(state[a]) && state[a+1].equal?(REST)
          state[a]=REST
        when 'HASHCAT'
          return {} unless state[a].equal?(EMPTY) && state[a+1].equal?(EMPTY)
          # The pinned vm_core_hash_merge performs zero item iterations.
          # It does not dispatch hash/eql? or write any caller register.
          merges << index
        when 'SEND0','SSEND0','SEND','SSEND'
          return {} unless %w[SEND0 SSEND0].include?(op) || c==0
          selector=record['symbols'][b]
          return {} if FactEffects::FRAME_PUBLICATION_SELECTORS.include?(selector)
          return {} if op.start_with?('SEND') && [REST,EMPTY].include?(state[a])
          # Fresh private containers are not exposed through this no-arg call.
          state.delete_if { |slot,_| slot>=a }
        when 'SENDB','SSENDB'
          return {} unless c==255 && state[a+1].equal?(REST) &&
            state[a+2].equal?(EMPTY) && [BLOCK,NIL].include?(state[a+3])
          calls << index
          presence=state[a+3].equal?(NIL) ? 'known_nil' : block_presence
          presences[index]=presence if %w[known_nil known_non_nil].include?(presence)
          state.clear
        else
          effect=OpcodeRegisterEffects.describe(record,row)
          return {} unless effect.local_normal? || %w[RETURN RETSELF RETNIL RETTRUE RETFALSE NOP].include?(op)
          effect.writes.each { |slot|state.delete(slot) } if effect.local_normal?
        end
      end
      {'empty_merge_indices'=>merges.freeze,'empty_keyword_call_indices'=>calls.freeze,
        'block_presence_by_index'=>presences.freeze}.freeze
    rescue StandardError, SystemStackError
      {}
    end
  end
end
