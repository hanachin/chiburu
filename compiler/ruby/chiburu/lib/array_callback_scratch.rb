# frozen_string_literal: true
require_relative 'native_collection_runtime_ir'; module ChiburuPrototype
  class WatGenerator
    # Only leaf initializers without local captured cells can borrow these
    # records. No nested invocation or escaped closure can retain their token
    # or environment. Values allocated by the body stay in the ordinary arena.
    alias_method :generate_before_array_scratch, :generate
    def generate
      wat=generate_before_array_scratch
      @manifest['array_callback_scratch']=@array_callback_scratch_profile if @array_callback_scratch_profile
      wat
    end

    def array_callback_scratch_ids
      return [] unless @app_iteration_sites && @capture_slots
      ops=%w[ENTER MOVE LOADL LOADI LOADI_0 LOADI_1 LOADI_2 LOADI_3 LOADI_4 LOADI_5 LOADI_6 LOADI_7 LOADINEG LOADI16 LOADI32 LOADNIL LOADT LOADF ADDI SUBI ADD SUB MUL DIV EQ LT LE GT GE GETUPVAR SETUPVAR JMP JMPIF JMPNOT RETURN RETNIL RETTRUE RETFALSE APPARRAYFROZEN APPSPLATERROR]
      @app_iteration_sites.values.select{|s|s['count_register'] && !s['fill_register']}.map{|s|s['block_irep']}.uniq.select do |id|
        proc_function?(id) && @capture_slots[id].to_a.empty? && instructions(@snapshot['ireps'].fetch(id)).all?{|i|ops.include?(i['op'])}
      end.sort
    end

    alias_method :entry_before_array_scratch, :proc_entry_pc_wat
    def proc_entry_pc_wat(record)
      text=entry_before_array_scratch(record)
      return text unless array_callback_scratch_ids.include?(record['id'])
      spec=proc_entry_spec(record)
      return text unless spec.values_at(:required,:optional,:rest,:post)==[1,0,0,0]
      # Native initialize already supplies one immutable argument. Other arities
      # retain the existing positional binding, including missing nil values.
      "(if (i32.ne (local.get $argc) (i32.const 1)) (then #{text}))"
    end

    alias_method :scope_before_array_scratch, :capture_scope_entry_wat
    def capture_scope_entry_wat(record)
      return scope_before_array_scratch(record) unless array_callback_scratch_ids.include?(record['id'])
      "(local.set $capture_env (call $array_callback_env_#{record['id']} (i64.load offset=#{ClosureValues::OFFSETS.fetch(:env)} (i32.wrap_i64 (local.get $block)))))"
    end

    alias_method :retirement_before_array_scratch, :method_retirement_wat
    def method_retirement_wat(record)
      text=retirement_before_array_scratch(record)
      return text unless array_callback_scratch_ids.include?(record['id'])
      text+' (call $release_array_callback_record (local.get $method_token))'
    end

    alias_method :proc_runtime_before_array_scratch, :saved_proc_runtime_wat
    def saved_proc_runtime_wat
      text=proc_runtime_before_array_scratch
      ids=array_callback_scratch_ids
      return text if ids.empty?
      original='(call $record_activation (local.get $token)'
      text=text.sub(original,'(call $record_array_callback_activation (local.get $token)')
      @array_callback_scratch_profile={'version'=>1,'leaf_ireps'=>ids,'reused'=>'empty lexical environment, invocation record and one-argument input','tokens'=>'fresh on every invocation','escaping_values'=>'ordinary arena; never rewound'}
      text+ModuleIR::NativeCollectionRuntimeIR.array_callback_scratch_fields(self, ids: ids)









































    end
  end
end
