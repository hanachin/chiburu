# frozen_string_literal: true
require_relative 'runtime_edit'
module ChiburuPrototype
  module RubyIR
    # Reviewed copies of two producers; execution helpers and ProcCurryBuilder
    # remain inherited. Method conversion/cloning still needs separate migration.
    module GeneratedFunctions
      def definition_accessor(owner,name,writer)
        selector=name+(writer ? '=' : '')
        code=[{op:'ENTER',args:[writer ? (1<<18) : 0]}]
        code << {op:writer ? 'SETIV' : 'GETIV',args:[1,0]}
        code << {op:'RETURN',args:[1]}
        code.each_with_index{|instruction,index|instruction[:pc]=index;instruction[:size]=1}
        id=runtime_functions.append_owned([{id:0,nlocals:writer ? 2 : 1,nregs:3,ilen:3,
          symbols:['@'+name],pool:[],children:[],catch_handlers:[],instructions:code,
          local_names:writer ? ['value'] : []}],parent_id:0,update_rlen:false)
        register_guest_method(owner,selector,id)
      end
      def initializer_curry_proc(receiver,record,ins,total,strict,forward=false)
        # Keep the original slot allocation before the edit: even a failed
        # builder leaves that Ruby activation effect, as in GuestProcApi.
        slot=initializer_api_slot(record,receiver)
        records=RuntimeEdit.new(runtime_functions);parent=records.fetch(record[:id])
        wrapper,index=ProcCurryBuilder.new(records).build(parent,total,slot,strict,forward)
        parent['instructions'].find{|op|op['pc']==ins[:pc]}.merge!('op'=>'LAMBDA','args'=>[ins[:args][0],index],'proc_api_strict'=>strict)
        records.commit!
        @initializer_capture_slots=nil
        initializer_closure(@initializer_frames.last,wrapper['id'],strict)
      end
    end
  end
end
