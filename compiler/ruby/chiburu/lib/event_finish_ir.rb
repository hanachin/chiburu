# frozen_string_literal: true
require_relative 'shared_frame_ir'
module ChiburuPrototype
  module ModuleIR
    class EventFinish < SharedFrame
      def initialize(continuation:)
        raise Invalid,'boolean continuation required' unless [true,false].include?(continuation)
        @id='vm_aot_finish_event'.freeze
        @params={desc: :i32,frame: :i32,status: :i32,value: :i64,target: :i64,id: :i32,self: :i64,argv: :i32,argc: :i32,block: :i64,lexical: :i32,strict: :i32,at: :i32}.freeze
        @locals={next: :i32,out_status: :i32,out_value: :i64,out_target: :i64}.freeze
        @results=%i[i32 i64 i64 i32].freeze
        @origin=ModuleIR.freeze_copy({'stage'=>'event_finish','continuation'=>continuation})
        @nodes=[]
        if continuation
          @nodes<<branch(node(:i32_eq,get(:status),i32(7)),node(:return,i32(7),get(:value),
            call('vm_suspend_frame',*%i[frame id self argv argc block lexical strict at target].map { |n| get(n) }),i32(-1)))
        end
        @nodes.concat([call('vm_frame_event',*%i[desc frame status value target at].map { |n| get(n) }),
          *%i[out_target out_value out_status next].map { |n| node(:local_set,arguments:[n]) },
          *%i[out_status out_value out_target next].map { |n| get(n) }]).freeze
        freeze
      end
    end
  end
end
