# frozen_string_literal: true
module ChiburuPrototype; require_relative 'backref_ir'; require_relative 'vm_regexp_builtins_ir'
  module VmRegexpParity
    def initialize(snapshot,**options)
      snapshot=Marshal.load(Marshal.dump(snapshot))
      snapshot['ireps'][0]['symbols'] |= (1..9).map{|i|'$'+i.to_s}
      snapshot['ireps'][0]['symbols'] |= %w[__chiburu_backref_set __chiburu_backref_get __group __pre_match __post_match __last_group $~ $& $` $' $+]
      super(snapshot,**options)
    end
    def builtins
      base=super
      code="(if (i32.and (i32.eq (local.get $name) #{sid('read')}) (i32.and (i32.eq (local.get $kind) (i32.const 11)) (i32.eq (i32.load offset=32 (local.get $p)) (i32.const #{cid('Host')})))) (then (if (i32.eq (local.get $argc) (i32.const 2)) (then (local.set $v (call $new_array (i32.const 2))) (memory.copy (call $vm_array_data (local.get $v)) (local.get $argv) (i32.const 16)) (return (call $host_read (i32.const 2) (local.get $v)))))))"
      code+="(if (i32.and (i32.eq (local.get $name) #{sid('write')}) (i32.and (i32.eq (local.get $kind) (i32.const 11)) (i32.eq (i32.load offset=32 (local.get $p)) (i32.const #{cid('Host')})))) (then (if (i32.ne (local.get $argc) (i32.const 2)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (local.set $v (call $new_array (i32.const 2))) (memory.copy (call $vm_array_data (local.get $v)) (local.get $argv) (i32.const 16)) (return (call $host_read (i32.const 3) (local.get $v)))))"
      code+="(if (i32.eq (local.get $name) #{sid('__chiburu_backref_set')}) (then (return (call $vm_backref_set (call $vm_backref_parent (local.get $parent)) (i64.load (local.get $argv))))))"
      code+="(if (i32.eq (local.get $name) #{sid('__chiburu_backref_get')}) (then (return (i32.const 0) (call $vm_backref_get (call $vm_backref_parent (local.get $parent))) (i64.const 0))))"
      code+base
    end
    def runtime_template
      wat=super
      wat=wat.sub('(func $vm_exec ','(func $vm_exec_body ') unless @runtime_plan_only || wat.include?('{{native_object_runtime_fields}}')
      # VMInterpreter binds backref frame entry.
      writer=ModuleIR::BackrefWatWriter.new
      own=ModuleIR::AssemblyCatalog.capture_section { ModuleIR::AssemblyCatalog.join_sections(backref_irs.values.map { |ir| writer.write(ir) }) }
      globals=ModuleIR::Backref.globals.map { |global| ModuleIR::AssemblyField.new(:global,global) }
      @runtime_main_plan.append_fields(globals).append_section(own)
      return '' if @runtime_plan_only
      wat+writer.globals+own


    end
    def handler(op)
      if %w[GETGV SETGV].include?(op)
        name='(i32.load (i32.add (i32.load offset=24 (local.get $desc)) (i32.mul (local.get $b) (i32.const 4))))'
        if op=='GETGV'
          scoped="(call $vm_backref_special (local.get $frame) #{name}) (local.set $target) (local.set $value) (local.set $status) (if (local.get $status) (then (br $event))) #{put(a,'(local.get $value)')}"
        else
          scoped="(call $vm_backref_set (local.get $frame) #{reg(a)}) (local.set $target) (local.set $value) (local.set $status) (if (local.get $status) (then (br $event)))"
        end
        return "(if (i32.eq #{name} #{sid('$~')}) (then #{scoped}) (else #{super}))"
      end
      return super unless %w[GETSV SETSV].include?(op)
      name='(i32.load (i32.add (i32.load offset=24 (local.get $desc)) (i32.mul (local.get $b) (i32.const 4))))'
      code=op=='GETSV' ? "(call $vm_backref_special (local.get $frame) #{name})" : "(call $vm_backref_set (local.get $frame) #{reg(a)})"
      code+=' (local.set $target) (local.set $value) (local.set $status) (if (local.get $status) (then (br $event)))'
      code+=put(a,'(local.get $value)') if op=='GETSV'
      code
    end
    def backref_irs
      @backref_irs ||= ModuleIR::Backref::SIGNATURES.keys.to_h do |id|
        [id,ModuleIR::Backref.new(id,symbols:@symbol_ids,match_data_class:cid('MatchData'),type_error_class:type_error_class)]
      end.freeze
    end

  end
  GenericGenerator.prepend(VmRegexpParity)
  VmRegexpParity.prepend(ModuleIR::VmRegexpBuiltinsIR) unless VmRegexpParity.ancestors.include?(ModuleIR::VmRegexpBuiltinsIR)
end
