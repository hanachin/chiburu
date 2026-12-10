# frozen_string_literal: true
require_relative 'irep_flow_ir'
module ChiburuPrototype
  module ModuleIR
    # Source lowering metadata is validated and bound by the generator. This
    # object owns executable site semantics, including exceptional transfers.
    class SourceSite < IREPFlow
      KINDS=%i[unsupported defined_instance_variable defined_class_variable regexp_literal local_method].freeze
      def initialize(kind:,irep:,at:,bindings:)
        raise Invalid,'unknown source site' unless KINDS.include?(kind)
        raise Invalid,'invalid site location' unless [irep,at].all? { |v| v.is_a?(Integer) && v>=0 }
        @origin=ModuleIR.freeze_copy({'stage'=>'source_site','kind'=>kind.to_s,'irep'=>irep,'at'=>at})
        @bindings=ModuleIR.freeze_copy(bindings)
        body=case kind
        when :unsupported then failure(:failure,clear:true)+[branch(:event)]
        when :defined_instance_variable,:defined_class_variable then defined_operand(kind)
        when :regexp_literal then regexp_literal
        when :local_method then local_method
        end
        @nodes=[cond(op(:i32_and,op(:i32_eq,get(:id),i32(irep)),op(:i32_eq,get(:at),i32(at))),body)].freeze
        freeze
      end
      def lower_in_body(locals:,event_depth:,run_depth:,memory:)
        raise Invalid,'invalid site branch depths' unless [event_depth,run_depth].all? { |n| n.is_a?(Integer) && n>=0 } && event_depth!=run_depth
        labels=Array.new([event_depth,run_depth].max+1);labels[run_depth]=:run
        nodes.flat_map { |n| lower_node(n,locals,event_depth,memory,0,labels) }
      end
      private
      def bind(key) = @bindings.fetch(key)
      def op(name,*args) = node(name,*args)
      def branch(label) = node(:br,arguments:[label])
      def cond(test,yes,no=nil) = node(:if,test,bodies:no ? [yes,no] : [yes])
      def global(name) = node(:global_get,arguments:[Ref.new(:global,name.to_s)])
      def load(address,offset=0) = node(:i64_load,address,arguments:[offset,8])
      def load32(address,offset=0) = node(:i32_load,address,arguments:[offset,4])
      def store(address,value,offset=0) = node(:i64_store,address,value,arguments:[offset,8])
      def array(value) = call('vm_array_data',value)
      def pointer(value) = op(:i32_wrap_i64,value)
      def string(key)
        address,length=bind(key)
        call('string_copy',i32(address),i32(length))
      end
      def tuple = [node(:local_set,arguments:[:target]),node(:local_set,arguments:[:value]),node(:local_set,arguments:[:status])]
      def event = cond(get(:status),[branch(:event)])
      def failure(key,clear:false)
        out=[set(:status,i32(1)),set(:value,call('vm_exception_new',i32(bind(:exception_class)),string(key),i32(1),i64(0),i64(0)))]
        out<<set(:target,i64(0)) if clear
        out
      end
      def address = op(:i32_add,get(:regs),op(:i32_mul,i32(bind(:a)),i32(8)))
      def args_base = op(:i32_add,get(:regs),op(:i32_mul,op(:i32_add,i32(bind(:a)),i32(1)),i32(8)))
      def argument(index) = load(op(:i32_add,args_base,i32(index*8)))
      def strings_match(keys)
        keys.each_with_index.map do |key,index|
          actual=argument(index)
          node(:if,op(:i32_eq,call('vm_kind',actual),i32(1)),bodies:[[op(:i64_eq,call('vm_string_compare',actual,string(key)),i64(1))],[i32(0)]],results:[:i32])
        end.reduce { |left,right| op(:i32_and,left,right) }
      end
      def defined_operand(kind)
        found=if kind==:defined_instance_variable
          [call('vm_object_ivar_present',get(:self),i32(bind(:name_symbol))),*tuple,event,set(:target,i64(0))]
        else
          [set(:target,call('vm_object_full_ancestors',call('vm_object_variable_owner',global(:vm_target_class)))),
           set(:b,i32(0)),set(:value,i64(0)),
           node(:block,arguments:[:defined_cvar_done],bodies:[[node(:loop,arguments:[:defined_cvar_scan],bodies:[[
             node(:br_if,op(:i32_ge_u,get(:b),load32(pointer(get(:target)),32)),arguments:[:defined_cvar_done]),
             set(:scratch,load32(pointer(load(op(:i32_add,array(get(:target)),op(:i32_mul,get(:b),i32(8))))),32)),
             op(:drop,call('vm_object_class_variable_local',get(:scratch),i32(bind(:name_symbol)))),
             cond(global(:vm_class_variable_found),[set(:value,i64(6)),branch(:defined_cvar_done)]),
             set(:b,op(:i32_add,get(:b),i32(1))),branch(:defined_cvar_scan)
           ]])]]),set(:target,i64(0))]
        end
        [cond(op(:i32_eqz,strings_match(%i[operand token])),failure(:failure,clear:true)+[branch(:event)],
          found+[cond(op(:i64_eq,get(:value),i64(6)),[set(:value,string(:text))],[set(:value,i64(0))]),store(address,get(:value)),branch(:run)])]
      end
      def freeze_string(value)
        ptr=pointer(value)
        node(:i32_store,ptr,op(:i32_or,load32(ptr,4),i32(1)),arguments:[4,4])
      end
      def regexp_literal
        pattern=load(args_base);flags=argument(1);token=argument(2)
        bad=failure(:failure)+[branch(:event)]
        invalid=[op(:i32_ne,call('vm_kind',pattern),i32(1)),op(:i64_ne,flags,i64(bind(:options)*8+1)),
          op(:i32_ne,call('vm_kind',token),i32(1)),op(:i64_ne,call('vm_string_compare',token,string(:token)),i64(1))]
        invalid.map { |test| cond(test,bad) }+[
          set(:value,call('vm_string_char_slice',pattern,i64(1),call('vm_string_char_length',pattern))),freeze_string(get(:value)),
          set(:scratch,pointer(call('new_array',i32(2)))),store(array(op(:i64_extend_i32_u,get(:scratch))),get(:value)),
          store(array(op(:i64_extend_i32_u,get(:scratch))),flags,8),set(:target,call('new_array',i32(2))),
          store(array(get(:target)),string(:url)),store(array(get(:target)),op(:i64_extend_i32_u,get(:scratch)),8),
          call('host_read',i32(2),get(:target)),*tuple,event,
          set(:value,call('vm_instance',i32(bind(:regexp_class)))),store(address,get(:value)),
          call('vm_object_ivar',get(:value),i32(bind(:source_symbol)),load(array(op(:i64_extend_i32_u,get(:scratch)))),i32(1)),*tuple,event,
          call('vm_object_ivar',load(address),i32(bind(:options_symbol)),flags,i32(1)),*tuple,event,freeze_string(load(address)),branch(:run)]
      end
      def local_method
        block_index=op(:i32_add,i32(bind(:a)),op(:i32_add,i32(1),op(:i32_and,i32(bind(:c)),i32(15))))
        block_reg=load(op(:i32_add,get(:regs),op(:i32_mul,block_index,i32(8))))
        invocation=[call('vm_send',block_reg,i32(bind(:call_symbol)),i32(0),i32(0),get(:frame),i64(0)),*tuple]
        public_result=cond(op(:i32_eqz,global(:vm_found_visibility)),[set(:value,string(:text))])
        protected_test=op(:i32_eq,global(:vm_found_visibility),i32(2))
        protected_result=cond(protected_test,failure(:protected))
        native_result=cond(protected_test,failure(:protected),[
          cond(op(:i32_eqz,global(:vm_found_visibility)),[
            cond(call('vm_object_respond_to',get(:target),i32(bind(:method_symbol))),[set(:value,string(:text))],failure(:hook))])])
        result=[set(:target,get(:value)),set(:scratch,call('vm_lookup',call('vm_object_dispatch_class',get(:target)),i32(bind(:method_symbol)))),
          set(:value,i64(0)),cond(op(:i32_ge_s,get(:scratch),i32(0)),[public_result,protected_result]),
          cond(op(:i32_eq,get(:scratch),i32(-3)),[native_result]),cond(op(:i32_eq,get(:scratch),i32(-1)),failure(:hook))]
        [cond(op(:i32_ne,call('vm_positional_count',i32(bind(:c))),i32(3)),[
          set(:status,i32(1)),set(:value,call('vm_error',i32(bind(:argument_error_class)))),branch(:event)]),
         cond(op(:i32_eqz,strings_match(%i[method token local])),failure(:failure),invocation+[
           cond(op(:i32_eq,get(:status),i32(1)),[set(:value,i64(0)),set(:status,i32(0))],[event,*result])]),
         event,store(address,get(:value)),branch(:run)]
      end
    end
  end
end
