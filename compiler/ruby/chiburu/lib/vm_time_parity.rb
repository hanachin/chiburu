# frozen_string_literal: true
module ChiburuPrototype
  require_relative 'vm_time_parity_ir'
  module VmTimeParity
    TIME_IMPORTS='(import "tiny_host" "time_now" (func $vm_time_now (result f64))) (import "tiny_host" "time_local_epoch" (func $vm_time_local_epoch (param i32 i32 i32 i32 i32 i32) (result f64))) (import "tiny_host" "time_local_offset" (func $vm_time_local_offset (param f64) (result i32))) (import "tiny_host" "time_local_dst" (func $vm_time_local_dst (param f64) (result i32)))'
    def generate
      wat=super; return wat if @module_assembly_ir || (@full_direct && !@trim)
      wat.include?('(call $vm_time_') ? wat.sub('(module','(module '+TIME_IMPORTS) : wat
    end
    def builtins
      base=super
      return base unless cid('Time')>0
      condition="(i32.and (i32.eq (local.get $kind) (i32.const 11)) (i32.eq (i32.load offset=32 (local.get $p)) (i32.const #{cid('Time')})))"
      result=->(v){"(return (i32.const 0) #{v} (i64.const 0))"}
      code=scalar_arm('__clock_millis',result.call('(call $vm_box_float (call $vm_time_now))'),condition:condition)
      args=(0...6).map{|i|"(i32.wrap_i64 (i64.shr_s (i64.load offset=#{i*8} (local.get $argv)) (i64.const 3)))"}.join(' ')
      code+=scalar_arm('__local_epoch',result.call("(call $vm_box_float (call $vm_time_local_epoch #{args}))"),condition:condition,arity:6)
      %w[offset dst].each do |part|
        code+=scalar_arm('__local_'+part,result.call("(i64.or (i64.shl (i64.extend_i32_s (call $vm_time_local_#{part} (call $vm_number (i64.load (local.get $argv))))) (i64.const 3)) (i64.const 1))"),condition:condition,arity:1)
      end
      code+base
    end
    def native_imports_ir
      imports=super
      return imports unless (@runtime_main_plan || !@trim) && cid('Time')>0
      signatures = {'time_now'=>[[],[:f64]], 'time_local_epoch'=>[[:i32]*6,[:f64]],
        'time_local_offset'=>[[:f64],[:i32]], 'time_local_dst'=>[[:f64],[:i32]]}
      signatures.map do |name,(params,results)|
        ModuleIR::Function.new(id:'vm_'+name,params:params,results:results,import:['tiny_host',name])
      end + imports
    end
  end
  GenericGenerator.prepend(VmTimeParity)
  VmTimeParity.prepend(ModuleIR::VmTimeParityTypedBuiltins) unless VmTimeParity.ancestors.include?(ModuleIR::VmTimeParityTypedBuiltins)
end
