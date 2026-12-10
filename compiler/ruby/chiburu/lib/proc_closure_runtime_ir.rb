# frozen_string_literal: true

require_relative 'shared_frame_ir'
require_relative 'closure_values'
require_relative 'proc_return_control_ir'

module ChiburuPrototype
  module ModuleIR
    # Structural builders for the stable, non-dispatch portions of the saved
    # Proc runtime. Dynamic dispatch cases are provided separately by callers.
    class ProcClosureRuntime < SharedFrame
      SIGNATURES={
        'new_request_proc'=>[{code: :i32,flags: :i32,self: :i64,env: :i64,owner: :i64,guard: :i64,home: :i64,state: :i32},{p: :i32},[:i64]],
        'new_saved_proc_error'=>[{message: :i64,class: :i32},{p: :i32},[:i64]],
        'proc_parent'=>[{token: :i64},{parent: :i64,p: :i32},[:i64]],
        'validate_proc_invocation'=>[{token: :i64,closure: :i64,code: :i32},{p: :i32},[]],
        'dispatch_saved_proc'=>[{ctx: :i32,closure: :i64,args: :i32,argc: :i32,block: :i64},{p: :i32,code: :i32,token: :i64},%i[i32 i64 i64]],
        'dispatch_saved_proc_channels'=>[{ctx: :i32,closure: :i64,args: :i32,argc: :i32,kwargs: :i64,passed: :i64},{p: :i32,code: :i32,token: :i64,owned: :i32},%i[i32 i64 i64]]
      }.transform_values { |entry| entry.map(&:freeze).freeze }.freeze

      def initialize(id, cases: [])
        @params,@locals,@results=SIGNATURES.fetch(id) { raise Invalid, 'unknown Proc closure runtime helper' }
        @id=id.dup.freeze
        @cases=ModuleIR.freeze_copy(cases)
        @origin=ModuleIR.freeze_copy({'stage'=>'proc_closure_runtime','helper'=>id,
          'closure_kind'=>ClosureValues::CLOSURE_KIND,'closure_bytes'=>ClosureValues::CLOSURE_BYTES,
          'proc_invocation_kind'=>ClosureValues::PROC_INVOCATION_KIND})
        @nodes=build_proc_runtime(id).freeze
        freeze
      end

      def function
        slots=(params.keys+locals.keys).each_with_index.to_h
        Function.new(id:id,params:params.values,locals:locals.values,results:results,
          body:lower(locals:slots),origin:origin)
      end

      def self.runtime_fields(cases:, channels: false, literal_return: false)
        writer=SharedFrameWatWriter.new
        fields=[
          writer.write(new('new_request_proc')),
          writer.write(new('new_saved_proc_error')),
          '(global $current_proc_token (export "_gate37_current_proc_token") (mut i64) (i64.const 0))',
          writer.write(new('proc_parent')),
          writer.write(ProcReturnControl.new('validate_literal_return_owner')),
          writer.write(ProcReturnControl.new('validate_saved_proc_return_target')),
          '(global $proc_active_count (export "_gate37_proc_active_count") (mut i32) (i32.const 0))',
          writer.write(new('validate_proc_invocation')),
          writer.write(new('dispatch_saved_proc',cases:cases))
        ]
        fields.insert(5,writer.write(ReturnControl.new('validate_return_target'))) if literal_return
        fields << writer.write(new('dispatch_saved_proc_channels',cases:cases)) if channels
        fields.join("\n")
      end

      private
      def i32_load(base,offset=0) = node(:i32_load,base,arguments:[offset,4])
      def i64_load(base,offset=0) = node(:i64_load,base,arguments:[offset,8])
      def i32_store(base,value,offset=0) = node(:i32_store,base,value,arguments:[offset,4])
      def i64_store(base,value,offset=0) = node(:i64_store,base,value,arguments:[offset,8])
      def guard(condition) = node(:if,condition,bodies:[[node(:unreachable)]])

      def build_proc_runtime(id)
        case id
        when 'new_request_proc'
          [set(:p,call('alloc',i32(ClosureValues::CLOSURE_BYTES))),
           call('init_header',get(:p),i32(ClosureValues::CLOSURE_KIND),i32(ClosureValues::CLOSURE_BYTES-32)),
           i32_store(get(:p),i32(ClosureValues::CLASS_IDS.fetch('Proc')),8),
           i32_store(get(:p),get(:code),32),i32_store(get(:p),get(:flags),36),
           i64_store(get(:p),get(:self),40),i64_store(get(:p),get(:env),48),
           i64_store(get(:p),get(:owner),56),i64_store(get(:p),get(:guard),64),
           i64_store(get(:p),i64(0),72),
           i32_store(get(:p),node(:i32_or,get(:state),i32(ClosureValues::INACTIVE_BREAK)),84),
           i64_store(get(:p),get(:home),88),node(:i64_extend_i32_u,get(:p))]
        when 'new_saved_proc_error'
          [set(:p,call('alloc',i32(40))),call('init_header',get(:p),i32(7),i32(8)),
           i32_store(get(:p),get(:class),8),i64_store(get(:p),get(:message),32),
           node(:i64_extend_i32_u,get(:p))]
        when 'proc_parent'
          [set(:parent,i64_load(call('find_activation',get(:token)),16)),
           node(:if,node(:i64_eqz,get(:parent)),bodies:[[node(:return,i64(0))]]),
           set(:p,call('find_activation',get(:parent))),
           node(:if,node(:i32_eq,i32_load(get(:p),8),i32(ClosureValues::PROC_INVOCATION_KIND)),
             bodies:[[node(:return,get(:parent))]]),i64(0)]
        when 'validate_proc_invocation'
          [set(:p,call('find_activation',get(:token))),
           guard(node(:i32_or,node(:i32_ne,i32_load(get(:p),8),i32(ClosureValues::PROC_INVOCATION_KIND)),
             node(:i32_ne,i32_load(get(:p),12),i32(1)))),
           guard(node(:i64_ne,i64_load(get(:p),24),get(:closure))),
           guard(node(:i32_ne,i32_load(get(:p),32),get(:code)))]
        when 'dispatch_saved_proc','dispatch_saved_proc_channels'
          dispatch_saved_proc
        end
      end

      def dispatch_saved_proc
        raise Invalid,'dispatch cases must be an array of code/mode descriptors' unless @cases.is_a?(Array) && @cases.all? { |entry| entry.is_a?(Hash) && entry['code'].instance_of?(Integer) && entry['modes'].is_a?(Array) && !entry['modes'].empty? && entry['modes'].all? { |mode| mode.instance_of?(Integer) } }
        mode_cases=@cases.map do |entry|
          checks=entry.fetch('modes').map do |mode|
            node(:i32_eq,i32_load(get(:p),36),i32(mode))
          end
          mode_guard=checks.reduce { |left,right| node(:i32_or,left,right) }
          block_arg=@id=='dispatch_saved_proc_channels' ? get(:kwargs) : i64(0)
          dispatch_call=node(:call,get(:ctx),i64_load(get(:p),40),get(:args),get(:argc),block_arg,get(:closure),get(:token),arguments:[Ref.new(:function,"App_block_#{entry.fetch('code')}")])
          node(:if,node(:i32_eq,get(:code),i32(entry.fetch('code'))),bodies:[[
            guard(node(:i32_eqz,mode_guard)),node(:return,dispatch_call)
          ]])
        end
        parent=node(:if,node(:i64_eqz,node(:global_get,arguments:[Ref.new(:global,'current_proc_token')])),
          bodies:[[node(:global_get,arguments:[Ref.new(:global,'current_method_token')])],
            [node(:global_get,arguments:[Ref.new(:global,'current_proc_token')])]],results:[:i64])
        body=[]
        if @id=='dispatch_saved_proc_channels'
          body.concat([set(:owned,call('alloc',node(:i32_mul,node(:i32_add,get(:argc),i32(1)),i32(8)))),
            node(:memory_copy,get(:owned),get(:args),node(:i32_mul,get(:argc),i32(8))),
            i64_store(node(:i32_add,get(:owned),node(:i32_mul,get(:argc),i32(8))),get(:passed)),set(:args,get(:owned))])
        end
        body.concat([set(:p,call('capture_validate_object',get(:closure),i32(ClosureValues::CLOSURE_KIND))),
         set(:code,i32_load(get(:p),32)),set(:token,node(:global_get,arguments:[Ref.new(:global,'block_next_token')])),
         node(:global_set,node(:i64_add,get(:token),i64(1)),arguments:[Ref.new(:global,'block_next_token')]),
         node(:global_set,node(:i32_add,node(:global_get,arguments:[Ref.new(:global,'block_token_count')]),i32(1)),arguments:[Ref.new(:global,'block_token_count')]),
         call('record_activation',get(:token),i32(ClosureValues::PROC_INVOCATION_KIND),parent,get(:closure),get(:code),i64_load(get(:p),40)),
         node(:global_set,node(:i32_add,node(:global_get,arguments:[Ref.new(:global,'proc_active_count')]),i32(1)),arguments:[Ref.new(:global,'proc_active_count')]),
         *mode_cases,node(:unreachable)])
        body
      end
    end
  end
end
