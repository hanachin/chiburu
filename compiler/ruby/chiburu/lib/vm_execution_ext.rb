# frozen_string_literal: true
require_relative 'native_static_runtime_ir'; require_relative 'proc_metadata'; require_relative 'proc_runtime_ir'; require_relative 'exception_runtime_ir'; require_relative 'vm_execution_native_ir'; require_relative 'vm_execution_builtins_ir'
module ChiburuPrototype
  # Shared interpreter semantics. Core API implementations remain independent.
  module VmExecutionExt
    def proc_class = cid('Proc')
    def name_error_class = cid('NameError')
    def uncaught_throw_class = cid('UncaughtThrowError')

    def globals_table
      @globals_table ||= begin
        values=Array.new(@symbol_ids.values.max+1,0)
        @snapshot.fetch('global_variables',{}).each{|name,value|values[@symbol_ids.fetch(name)]=@restored.value_number(value)}
        blob(values.pack('Q<*'))
      end
    end

    def runtime_template
      template=super
      append=->(&producer) do
        section=ModuleIR::AssemblyCatalog.capture_section(&producer)
        @runtime_main_plan.append_section(section)
        @runtime_plan_only ? '' : section
      end

















      template+=append.call { VmExecutionNativeIR.write_generated_field(self,'vm_exception_class_name') }





      text=append.call { ModuleIR::AssemblyCatalog.join_sections(build_exception_runtime_irs.values.first(8).map { |ir| ModuleIR::ExceptionRuntimeWatWriter.new.write(ir) }) }
      template+=text
      template+=append.call { VmExecutionNativeIR.write_generated_field(self,'vm_proc_parameters') }

      @runtime_main_plan.append_fields(ModuleIR::ExceptionRuntime.globals.map { |global| ModuleIR::AssemblyField.new(:global,global) })
      template+=(@runtime_plan_only ? '' : ModuleIR::ExceptionRuntimeWatWriter.new.globals)+append.call { ModuleIR::AssemblyCatalog.join_sections(exception_runtime_irs.values.drop(8).map { |ir| ModuleIR::ExceptionRuntimeWatWriter.new.write(ir) }) }
      template+=append.call { ModuleIR::AssemblyCatalog.join_sections(build_proc_runtime_irs.values.map { |ir| ModuleIR::SharedFrameWatWriter.new.write(ir) }) }
      

      # vm_send's final missing-method path is represented structurally by
      # GenericRuntimeNativeIR before the final placeholder substitution.

      # Export a class name map for guest errors, including user subclasses.
      @snapshot.fetch('classes').each do |name,data|
        next unless name.match?(/\A[A-Za-z_][A-Za-z_0-9:]*\z/)
        global=ModuleIR::Global.new(id:"guest_class_#{name}",type: :i32,mutable:false,value:data.fetch('id'))
        @runtime_main_plan.append_fields([ModuleIR::AssemblyField.new(:global,global,exports:["_guest_class_#{name}"],anonymous:true)])
        unless @runtime_plan_only
        declaration="(global (export \"_guest_class_#{name}\") i32 (i32.const #{data.fetch('id')}))"
          template+="\n"+declaration
        end
      end
      template
    end

    def builtins
      check=lambda{|condition|"(if #{condition} (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0))))"}
      arm=lambda{|name,body|"(if (i32.eq (local.get $name) #{sid(name)}) (then #{body}))"}
      ret=lambda{|value|"(return (i32.const 0) #{value} (i64.const 0))"}
      code=''
      code+=arm.call('catch','(return (call $vm_catch (local.get $argv) (local.get $argc) (local.get $block) (local.get $parent)))')
      code+=arm.call('throw','(return (call $vm_throw (local.get $argv) (local.get $argc)))')
      %w[proc lambda].each do |name|
        code+=arm.call(name,check.call('(local.get $argc)')+"(if (i32.ne (call $vm_kind (local.get $block)) (i32.const 10)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0))))"+ret.call(name=='lambda' ? '(call $vm_proc_strict_copy (local.get $block))' : '(call $vm_proc_capture (local.get $block))'))
      end
      code+=arm.call('new',"(if (i32.and (i32.eq (local.get $kind) (i32.const 11)) (i32.eq (i32.load offset=32 (local.get $p)) (i32.const #{proc_class}))) (then #{check.call('(local.get $argc)')} (if (i64.eqz (local.get $block)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) #{ret.call('(local.get $block)')}))")
      code+='(if (i32.eq (local.get $kind) (i32.const 10)) (then '
      %w[call yield === []].each{|name|code+=arm.call(name,'(return (call $vm_proc_call (local.get $p) (local.get $argv) (local.get $argc) (local.get $block)))')}
      code+=arm.call('to_proc',check.call('(local.get $argc)')+ret.call('(local.get $self)'))
      %w[<< >>].each do |name|
        code+=arm.call(name,check.call('(i32.ne (local.get $argc) (i32.const 1))')+"(if (i32.and (i32.ne (call $vm_kind (i64.load (local.get $argv))) (i32.const 10)) (i32.eqz (call $vm_object_respond_to (i64.load (local.get $argv)) #{sid('call')}))) (then (return (i32.const 1) (call $vm_error (i32.const #{type_error_class})) (i64.const 0))))"+ret.call("(call $vm_proc_compose (local.get $self) (i64.load (local.get $argv)) (i32.const #{name=='<<' ? 1 : 0}))"))
      end
      code+=arm.call('curry',"(return (call $vm_proc_curry (local.get $self) (local.get $argv) (local.get $argc)))")
      code+=arm.call('lambda?',check.call('(local.get $argc)')+ret.call('(select (i64.const 6) (i64.const 2) (i32.and (i32.load offset=36 (local.get $p)) (i32.const 1)))'))
      code+=arm.call('parameters',check.call('(local.get $argc)')+"(if (i32.and (i32.load offset=36 (local.get $p)) (i32.const 4)) (then (local.set $v (call $new_array (i32.const 0))) (local.set $t (call $new_array (i32.const 1))) (i64.store (call $vm_array_data (local.get $t)) (i64.const #{(@symbol_ids.fetch('rest')<<3)|3})) (drop (call $app_array_push (local.get $v) (local.get $t))) (return (i32.const 0) (local.get $v) (i64.const 0))) )"+ret.call('(call $vm_proc_parameters (i32.load offset=32 (local.get $p)) (i32.and (i32.load offset=36 (local.get $p)) (i32.const 1)))'))
      code+=arm.call('arity',check.call('(local.get $argc)')+ret.call('(call $vm_proc_arity (local.get $self))'))
      %w[inspect to_s].each{|name|code+=arm.call(name,check.call('(local.get $argc)')+ret.call('(call $vm_proc_inspect (local.get $self))'))}
      code+='))'
      code+=arm.call('new',"(if (i32.and (i32.eq (local.get $kind) (i32.const 11)) (call $vm_class_descendant (i32.load offset=32 (local.get $p)) (i32.const #{exception_class}))) (then (local.set $v (call $vm_exception_new (i32.load offset=32 (local.get $p)) (i64.const 0) (i32.const 0) (i64.const 0) (i64.const 0))) (call $vm_send (local.get $v) #{sid('initialize')} (local.get $argv) (local.get $argc) (local.get $parent) (local.get $block)) (local.set $t) (local.set $init_value) (local.set $s) (if (local.get $s) (then (return (local.get $s) (local.get $init_value) (local.get $t)))) #{ret.call('(local.get $v)')}))")
      code+=arm.call('exception',"(if (i32.and (i32.eq (local.get $kind) (i32.const 11)) (call $vm_class_descendant (i32.load offset=32 (local.get $p)) (i32.const #{exception_class}))) (then #{check.call('(i32.gt_u (local.get $argc) (i32.const 1))')} (local.set $v (call $vm_exception_new (i32.load offset=32 (local.get $p)) (i64.const 0) (i32.const 0) (i64.const 0) (i64.const 0))) (call $vm_send (local.get $v) #{sid('initialize')} (local.get $argv) (local.get $argc) (local.get $parent) (local.get $block)) (local.set $t) (local.set $init_value) (local.set $s) (if (local.get $s) (then (return (local.get $s) (local.get $init_value) (local.get $t)))) #{ret.call('(local.get $v)')}))")
      code+="(if (i32.eq (local.get $kind) (i32.const 7)) (then "
      code+=arm.call('initialize',"(return (call $vm_exception_initialize (local.get $self) (local.get $argv) (local.get $argc)))")
      %w[to_s message].each{|name|code+=arm.call(name,check.call('(local.get $argc)')+ret.call('(i64.load offset=32 (local.get $p))'))}
      code+=arm.call('inspect',check.call('(local.get $argc)')+ret.call('(call $vm_exception_inspect (local.get $self))'))
      {'name'=>40,'args'=>48,'tag'=>40,'value'=>48}.each{|name,offset|code+=arm.call(name,check.call('(local.get $argc)')+ret.call("(i64.load offset=#{offset} (local.get $p))"))}
      code+=arm.call('backtrace',check.call('(local.get $argc)')+ret.call('(call $new_array (i32.const 0))'))
      code+=arm.call('exception',check.call('(i32.gt_u (local.get $argc) (i32.const 1))')+"(if (i32.or (i32.eqz (local.get $argc)) (i64.eq (i64.load (local.get $argv)) (local.get $self))) (then #{ret.call('(local.get $self)')}))"+ret.call('(call $vm_exception_new (i32.load offset=8 (local.get $p)) (i64.load (local.get $argv)) (i32.const 1) (i64.load offset=40 (local.get $p)) (i64.load offset=48 (local.get $p)))'))
      code+=arm.call('==',check.call('(i32.ne (local.get $argc) (i32.const 1))')+ret.call('(call $vm_exception_equal (local.get $self) (i64.load (local.get $argv)))'))
      code+='))'
      code+=arm.call('raise',"(return (call $vm_raise (local.get $argv) (local.get $argc) (local.get $parent)))")
      code+=arm.call('fail',"(return (call $vm_raise (local.get $argv) (local.get $argc) (local.get $parent)))")
      code+super
    end

    def vm_proc_parameters_runtime = VmExecutionNativeIR.write_generated_field(self,'vm_proc_parameters')































































































    def handler(op)
      case op
      when 'ENTER'
        code=super
        start=code.index(' (if (i32.and (local.get $a) (i32.const 1))')
        return code unless start
        slot='(i32.add (call $vm_keyword_slot (local.get $a)) (i32.ne (i32.and (local.get $a) (i32.const 126)) (i32.const 0)))'
        code[0...start]+" (if (i32.and (local.get $a) (i32.const 1)) (then (i64.store (i32.add (local.get $regs) (i32.mul #{slot} (i32.const 8))) (local.get $block))))"
      when 'HASHADD'
        key=reg('(i32.add (local.get $a) (i32.add (i32.mul (local.get $scratch) (i32.const 2)) (i32.const 1)))')
        val=reg('(i32.add (local.get $a) (i32.add (i32.mul (local.get $scratch) (i32.const 2)) (i32.const 2)))')
        "(local.set $scratch (i32.const 0)) (loop $hash_add (if (i32.lt_u (local.get $scratch) (local.get $b)) (then (call $vm_hash_set_at #{reg(a)} #{key} #{val} (local.get $frame)) (local.set $target) (local.set $value) (local.set $status) (if (local.get $status) (then (br $event))) (local.set $scratch (i32.add (local.get $scratch) (i32.const 1))) (br $hash_add))))"
      when 'HASHCAT'
        "(call $vm_core_hash_merge #{reg(a)} (i32.add (local.get $regs) (i32.mul (i32.add (local.get $a) (i32.const 1)) (i32.const 8))) (i32.const 1)) (local.set $target) (local.set $value) (local.set $status) (if (local.get $status) (then (br $event)))"
      when 'SETIV'
        super.sub('(then unreachable)','(then (local.set $status (i32.const 1)) (local.set $value (call $vm_error (i32.const '+frozen_error_class.to_s+'))) (br $event))')
      else
        super
      end
    end
    def proc_runtime_irs = (@proc_runtime_irs || {}).dup.freeze
    def build_proc_runtime_irs
      @proc_runtime_irs = begin
        bindings=ModuleIR::ProcRuntime::BINDINGS.to_h { |name| [name,name==:records ? @records : public_send(name)] }
        ModuleIR::ProcRuntime::SIGNATURES.keys.to_h { |id| [id,ModuleIR::ProcRuntime.new(id,lexical_super:true,**bindings)] }.freeze
      end
    end

    def exception_runtime_irs = (@exception_runtime_irs || {}).dup.freeze
    def build_exception_runtime_irs
      bindings=ModuleIR::ExceptionRuntime::BINDINGS.to_h { |name| [name,public_send(name)] }
      @exception_runtime_irs=ModuleIR::ExceptionRuntime::SIGNATURES.keys.to_h { |id| [id,ModuleIR::ExceptionRuntime.new(id,**bindings)] }.freeze
    end

  end
  GenericGenerator.prepend(VmExecutionExt)
  VmExecutionExt.prepend(ModuleIR::VmExecutionBuiltinsIR) unless VmExecutionExt.ancestors.include?(ModuleIR::VmExecutionBuiltinsIR)
end
