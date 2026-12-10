# frozen_string_literal: true
require_relative 'block_argument_flow'
require_relative 'receiver_dispatch_context'
module ChiburuPrototype
  # The reviewed lexical GETCONST raises NameError without Ruby re-entry if
  # no saved/fallback value exists. A short callback-free entry prefix can
  # therefore have no normal continuation. Handler-bearing bodies stay TOP.
  class AbsentConstantPrefix
    LOCAL=%w[NOP MOVE LOADNIL LOADTRUE LOADFALSE LOADI8 LOADINEG LOADI__1
      LOADI_0 LOADI_1 LOADI_2 LOADI_3 LOADI_4 LOADI_5 LOADI_6 LOADI_7
      LOADI16 LOADI32 LOADSYM STRING OCLASS SETIV].freeze
    def initialize(snapshot)
      @snapshot=snapshot
      @records=snapshot.fetch('ireps',[]).to_h { |r|[r['id'],r] }
      @cfg=CallableBodyClosure.new(snapshot)
      @operands=BlockArgumentFlow.new(snapshot)
      @graph=ReceiverDispatchContext.new(snapshot)
    end
    def prove(record:, runtime_bound:)
      return nil unless runtime_bound == true && record.is_a?(Hash) &&
        @records[record['id']].equal?(record) && @graph.metadata_complete? &&
        record['catch_handlers']==[] && record['children']==[]
      scope=@cfg.analyze_record(record)
      return nil unless scope.complete? && @operands.send(:validate_frame,record)[:valid]
      return nil unless @operands.send(:validate_operand_tables,record,
        reject_unmodeled_control_flow:true).nil?
      rows=record['instructions']
      first=rows.first
      return nil unless first && first['op']=='ENTER' && first['args'].is_a?(Array) && first['args'].length==1
      spec=first['args'][0]
      # Required positional formals only: ENTER can reject arity, but has no
      # optional-default jump, rest/keyword packing or explicit block binding.
      return nil unless spec.is_a?(Integer) && spec>=0 && (spec & ~(31 << 18))==0
      required=spec >> 18
      return nil unless required<record['nlocals'] && required<record['nregs']
      rows.each_with_index do |row,index|
        next if index==0
        return nil if row.key?('core_operation') || row.key?('core_fixed')
        if row['op']=='GETCONST'
          name=record['symbols'][row['args'][1]]
          return nil unless absent?(name)
          return {'site'=>{'irep'=>record['id'],'pc'=>row['pc'],'op'=>'GETCONST'},
            'constant'=>name,'normal_reachable_indices'=>(0..index).to_a,
            'reason'=>'absent lexical constant raises NameError before normal continuation',
            'exception_path'=>'preserved; no handlers in this body',
            'selection_authorized'=>false,'retention_authorized'=>false}
        end
        next if LOCAL.include?(row['op'])
        next if row['op']=='HASH' && row['args'][1]==0
        return nil
      end
      nil
    rescue StandardError, SystemStackError
      nil
    end
    private
    def absent?(name)
      classes=@snapshot['classes'];scalars=@snapshot.fetch('scalar_constants',{})
      return false unless name.is_a?(String) && !name.empty? && classes.is_a?(Hash) && scalars.is_a?(Hash)
      return false if classes.key?(name) || scalars.key?(name)
      return false unless classes.values.all? do |row|
        row.is_a?(Hash) && row.fetch('constants',{}).is_a?(Hash) && !row.fetch('constants',{}).key?(name)
      end
      loader=@snapshot['source_loader']
      return false unless loader.nil? || loader.is_a?(Hash)
      autoloads=loader.is_a?(Hash) && loader.key?('autoloads') ? loader['autoloads'] : @snapshot.fetch('autoloads',[])
      autoloads.is_a?(Array) && autoloads.all? do |row|
        row.is_a?(Hash) && row['owner'].is_a?(String) && row['name'].is_a?(String) && row['name']!=name
      end
    end
  end
end
