# frozen_string_literal: true
require_relative 'module_ir'
require_relative 'native_instruction_tree_adapter'

module ChiburuPrototype
  module ModuleIR
    # Typed counterpart of VmRegexpParity#builtins, preserving its Host and
    # backreference arm order before the inherited builtin chain.
    module VmRegexpBuiltinsIR
      LOCALS = {self:0,name:1,argv:2,argc:3,parent:4,block:5,id:6,p:7,kind:8,init_value:9,v:10,s:11,t:12}.freeze
      def builtins_ir
        code=[]
        host=[*g(:kind),c32(11),i(:i32_eq),*load32(g(:p),32),c32(cid('Host')),i(:i32_eq),i(:i32_and)]
        read=[*g(:name),c32(@symbol_ids.fetch('read')),i(:i32_eq),*host,i(:i32_and),branch([
          *g(:argc),c32(2),i(:i32_eq),branch([
            *set(:v,call('new_array',c32(2))),
            *call('vm_array_data',g(:v)),*g(:argv),c32(16),Instruction.new(:memory_copy,arguments:[Ref.new(:memory,'linear_memory'),Ref.new(:memory,'linear_memory')]),
            *call('host_read',c32(2),g(:v)),i(:return)
          ])
        ])]
        code.concat(read)
        write=[*g(:name),c32(@symbol_ids.fetch('write')),i(:i32_eq),*host,i(:i32_and),branch([
          *g(:argc),c32(2),i(:i32_ne),branch(error_return(argument_error_class)),
          *set(:v,call('new_array',c32(2))),
          *call('vm_array_data',g(:v)),*g(:argv),c32(16),Instruction.new(:memory_copy,arguments:[Ref.new(:memory,'linear_memory'),Ref.new(:memory,'linear_memory')]),
          *call('host_read',c32(3),g(:v)),i(:return)
        ])]
        code.concat(write)
        code.concat([*g(:name),c32(@symbol_ids.fetch('__chiburu_backref_set')),i(:i32_eq),branch([
          *call('vm_backref_set',call('vm_backref_parent',g(:parent)),load64(g(:argv))),i(:return)
        ])])
        code.concat([*g(:name),c32(@symbol_ids.fetch('__chiburu_backref_get')),i(:i32_eq),branch([
          *result(call('vm_backref_get',call('vm_backref_parent',g(:parent))))
        ])])
        base=super
        own= if base.empty? || base.first.is_a?(Instruction)
          code
        else
          NativeInstructionTreeAdapter.sequence(code,locals:LOCALS.to_h{|name,index|[index,name.to_s]})
        end
        own+base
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
      def load32(addr,off=0) = [*addr,Instruction.new(:i32_load,arguments:[Ref.new(:memory,'linear_memory'),off,4])]
      def load64(addr,off=0) = [*addr,Instruction.new(:i64_load,arguments:[Ref.new(:memory,'linear_memory'),off,8])]
      def result(value) = [c32(0),*value,c64(0),i(:return)]
      def error_return(klass) = [c32(1),*call('vm_error',c32(klass)),c64(0),i(:return)]
      def branch(body) = Instruction.new(:if,bodies:[body],results:[])
    end
  end
end
