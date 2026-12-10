# frozen_string_literal: true
require_relative 'module_ir'
require_relative 'native_instruction_tree_adapter'

module ChiburuPrototype
  module ModuleIR
    # Typed counterpart of VmExecutionExt#builtins. The array returned here is
    # directly spliceable into the vm_send body; it contains no WAT fragments.
    module VmExecutionBuiltinsIR
      LOCALS = {self:0,name:1,argv:2,argc:3,parent:4,block:5,id:6,p:7,kind:8,init_value:9,v:10,s:11,t:12}.freeze

      def builtins_ir
        code=[]
        code.concat(arm('catch',exec_ret(call('vm_catch',g(:argv),g(:argc),g(:block),g(:parent)))))
        code.concat(arm('throw',exec_ret(call('vm_throw',g(:argv),g(:argc)))))
        %w[proc lambda].each do |name|
          body=check(g(:argc))+check_kind(call('vm_kind',g(:block)),10)+result(name=='lambda' ? call('vm_proc_strict_copy',g(:block)) : call('vm_proc_capture',g(:block)))
          code.concat(arm(name,body))
        end
        proc_class_new=[*and32(kind_is(11),[*load32(g(:p),32),c32(proc_class),i(:i32_eq)]),branch(
          check(g(:argc))+[*g(:block),i(:i64_eqz),branch(error_return(argument_error_class))]+result(g(:block)))]
        code.concat(arm('new',proc_class_new))
        proc_body=[]
        %w[call yield === []].each do |name|
          proc_body.concat(arm(name,exec_ret(call('vm_proc_call',g(:p),g(:argv),g(:argc),g(:block)))))
        end
        proc_body.concat(arm('to_proc',check(g(:argc))+result(g(:self))))
        %w[<< >>].each do |name|
          valid=[*call('vm_kind',load64(g(:argv))),c32(10),i(:i32_ne),*call('vm_object_respond_to',load64(g(:argv)),c32(@symbol_ids.fetch('call'))),i(:i32_eqz),i(:i32_and)]
          body=check([*g(:argc),c32(1),i(:i32_ne)])+[ *valid,branch(error_return(type_error_class)) ]+
            result(call('vm_proc_compose',g(:self),load64(g(:argv)),c32(name=='<<' ? 1 : 0)))
          proc_body.concat(arm(name,body))
        end
        proc_body.concat(arm('curry',exec_ret(call('vm_proc_curry',g(:self),g(:argv),g(:argc)))))
        proc_body.concat(arm('lambda?',check(g(:argc))+result([c64(6),c64(2),*load32(g(:p),36),c32(1),i(:i32_and),i(:select)])))
        params_body=check(g(:argc))+[*load32(g(:p),36),c32(4),i(:i32_and),branch(
          [*set(:v,call('new_array',c32(0))),*set(:t,call('new_array',c32(1))),*store64(call('vm_array_data',g(:t)),c64((@symbol_ids.fetch('rest')<<3)|3)),
           *call('app_array_push',g(:v),g(:t)),i(:drop),*result(g(:v))])]+result(call('vm_proc_parameters',*load32(g(:p),32),[*load32(g(:p),36),c32(1),i(:i32_and)]))
        proc_body.concat(arm('parameters',params_body))
        proc_body.concat(arm('arity',check(g(:argc))+result(call('vm_proc_arity',g(:self)))))
        %w[inspect to_s].each { |name| proc_body.concat(arm(name,check(g(:argc))+result(call('vm_proc_inspect',g(:self))))) }
        code.concat([*kind_is(10),branch(proc_body)])
        exception_desc=[*load32(g(:p),32)]
        code.concat(arm('new',[*and32(kind_is(11),call('vm_class_descendant',exception_desc,c32(exception_class))),
          branch(exception_create_body)]))
        code.concat(arm('exception',[*and32(kind_is(11),call('vm_class_descendant',exception_desc,c32(exception_class))),
          branch(check([*g(:argc),c32(1),i(:i32_gt_u)])+exception_create_body)]))
        exception_body=[]
        exception_body.concat(arm('initialize',exec_ret(call('vm_exception_initialize',g(:self),g(:argv),g(:argc)))))
        %w[to_s message].each { |name| exception_body.concat(arm(name,check(g(:argc))+result(load64(g(:p),32)))) }
        exception_body.concat(arm('inspect',check(g(:argc))+result(call('vm_exception_inspect',g(:self)))))
        {'name'=>40,'args'=>48,'tag'=>40,'value'=>48}.each { |name,off| exception_body.concat(arm(name,check(g(:argc))+result(load64(g(:p),off)))) }
        exception_body.concat(arm('backtrace',check(g(:argc))+result(call('new_array',c32(0)))))
        exception_method=check([*g(:argc),c32(1),i(:i32_gt_u)])+
          [*or32([*g(:argc),i(:i32_eqz)],[*load64(g(:argv)),*g(:self),i(:i64_eq)]),branch(result(g(:self)))]+ 
          result(call('vm_exception_new',*load32(g(:p),8),load64(g(:argv)),c32(1),load64(g(:p),40),load64(g(:p),48)))
        exception_body.concat(arm('exception',exception_method))
        exception_body.concat(arm('==',check([*g(:argc),c32(1),i(:i32_ne)])+result(call('vm_exception_equal',g(:self),load64(g(:argv))))))
        code.concat([*kind_is(7),branch(exception_body)])
        %w[raise fail].each { |name| code.concat(arm(name,exec_ret(call('vm_raise',g(:argv),g(:argc),g(:parent))))) }
        base=super
        return code+base if base.empty? || base.first.is_a?(Instruction)
        NativeInstructionTreeAdapter.sequence(code,locals:LOCALS.to_h{|name,index|[index,name.to_s]})+base
      end

      def builtins_nodes
        base=builtins_ir
        base.empty? || base.first.is_a?(Hash) ? base : NativeInstructionTreeAdapter.sequence(base,locals:LOCALS)
      end

      private
      def g(name) = Instruction.new(:local_get,arguments:[LOCALS.fetch(name)])
      def set(name,value) = [*value,Instruction.new(:local_set,arguments:[LOCALS.fetch(name)])]
      def c32(n) = Instruction.new(:i32_const,arguments:[n])
      def c64(n) = Instruction.new(:i64_const,arguments:[n])
      def i(op) = Instruction.new(op)
      def call(name,*args) = [*args.flat_map{|x|x.is_a?(Array) ? x : [x]},Instruction.new(:call,arguments:[Ref.new(:function,name)])]
      def call_node(name) = Instruction.new(:call,arguments:[Ref.new(:function,name)])
      def load32(addr,off=0) = [*addr,Instruction.new(:i32_load,arguments:[Ref.new(:memory,'linear_memory'),off,4])]
      def load64(addr,off=0) = [*addr,Instruction.new(:i64_load,arguments:[Ref.new(:memory,'linear_memory'),off,8])]
      def store64(addr,val,off=0) = [*addr,*val,Instruction.new(:i64_store,arguments:[Ref.new(:memory,'linear_memory'),off,8])]
      def and32(a,b) = [*a,*b,i(:i32_and)]
      def or32(a,b) = [*a,*b,i(:i32_or)]
      def kind_is(n) = [*g(:kind),c32(n),i(:i32_eq)]
      def result(val) = [c32(0),*val,c64(0),i(:return)]
      def exec_ret(val) = [*val,i(:return)]
      def arm(name,body) = [*g(:name),c32(@symbol_ids.fetch(name)),i(:i32_eq),branch(body)]
      def branch(body) = Instruction.new(:if,bodies:[body],results:[])
      def error_return(klass) = [c32(1),*call('vm_error',c32(klass)),c64(0),i(:return)]
      def check(condition) = [*condition,branch(error_return(argument_error_class))]
      def check_kind(expr,kind) = [*expr,c32(kind),i(:i32_ne),branch(error_return(argument_error_class))]
      def exception_create_body
        [*set(:v,call('vm_exception_new',*load32(g(:p),32),c64(0),c32(0),c64(0),c64(0))),
         *call('vm_send',g(:v),c32(@symbol_ids.fetch('initialize')),g(:argv),g(:argc),g(:parent),g(:block)),
         *%i[t init_value s].map{|name|Instruction.new(:local_set,arguments:[LOCALS.fetch(name)])},
         *g(:s),branch([*g(:s),*g(:init_value),*g(:t),i(:return)]),*result(g(:v))]
      end
    end
  end
end
