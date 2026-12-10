# frozen_string_literal: true
require_relative 'shared_frame_ir'
module ChiburuPrototype
  module ModuleIR
    class Backref < SharedFrame
      SIGNATURES={
        'vm_exec'=>[{id: :i32,self: :i64,argv: :i32,argc: :i32,block: :i64,lexical: :i32,strict: :i32},{previous: :i32,s: :i32,v: :i64,t: :i64},%i[i32 i64 i64]],
        'vm_backref_record'=>[{frame: :i32},{p: :i32},[:i32]],
        'vm_backref_frame_enter'=>[{frame: :i32,lexical: :i32},{p: :i32,owner: :i32},[]],
        'vm_backref_parent'=>[{frame: :i32},{},[:i32]],
        'vm_backref_get'=>[{frame: :i32},{},[:i64]],
        'vm_backref_set'=>[{frame: :i32,value: :i64},{},%i[i32 i64 i64]],
        'vm_backref_special'=>[{frame: :i32,name: :i32},{value: :i64,method: :i32,index: :i32,argc: :i32,args: :i32},%i[i32 i64 i64]]
      }.transform_values { |v| v.each(&:freeze).freeze }.freeze
      SYMBOLS=['$~','__group',*(1..9).map { |n| "$#{n}" },'$`',"$'",'$+','__pre_match','__post_match','__last_group'].freeze
      def self.globals
        %w[vm_backref_frames vm_current_frame].map { |id| Global.new(id:id,type: :i32,mutable:true,value:0) }.freeze
      end
      def initialize(id,symbols:,match_data_class:,type_error_class:)
        @params,@locals,@results=SIGNATURES.fetch(id) { raise Invalid,'unknown backref helper' }
        @id=id.dup.freeze;@symbols=SYMBOLS.to_h { |name| [name,symbols.fetch(name)] }.freeze
        raise Invalid,'invalid backref binding' unless [*@symbols.values,match_data_class,type_error_class].all? { |n| n.is_a?(Integer) && (0...2**32).cover?(n) }
        @origin=ModuleIR.freeze_copy({'stage'=>'backref','helper'=>id})
        @nodes=case id
        when 'vm_exec'
          [set(:previous,global('vm_current_frame')),call('vm_exec_body',*%i[id self argv argc block lexical strict].map { |n| get(n) }),
           *%i[t v s].map { |n| node(:local_set,arguments:[n]) },put_global('vm_current_frame',get(:previous)),get(:s),get(:v),get(:t)]
        when 'vm_backref_record' then record
        when 'vm_backref_frame_enter'
          [set(:p,call('vm_backref_record',get(:frame))),store(get(:p),global('vm_current_frame'),8),
           node(:if,get(:lexical),bodies:[[set(:owner,load(call('vm_backref_record',get(:lexical)),12))],[set(:owner,get(:frame))]]),
           store(get(:p),get(:owner),12),put_global('vm_current_frame',get(:frame))]
        when 'vm_backref_parent' then [load(call('vm_backref_record',get(:frame)),8)]
        when 'vm_backref_get' then [node(:i64_load,owner_record,arguments:[16,8])]
        when 'vm_backref_set'
          [branch(node(:i64_ne,get(:value),i64(0)),
            branch(node(:i32_eqz,call('vm_class_descendant',call('vm_class',get(:value)),i32(match_data_class))),
              node(:return,i32(1),call('vm_error',i32(type_error_class)),i64(0)))),
           store(owner_record,get(:value),16,:i64),i32(0),get(:value),i64(0)]
        when 'vm_backref_special' then special
        end.freeze
        freeze
      end
      private
      def owner_record = call('vm_backref_record',load(call('vm_backref_record',get(:frame)),12))
      def symbol(name) = i32(@symbols.fetch(name))
      def record
        [set(:p,global('vm_backref_frames')),
         node(:loop,arguments:[:find],bodies:[[branch(get(:p),
           branch(node(:i32_eq,load(get(:p),4),get(:frame)),node(:return,get(:p))),
           set(:p,load(get(:p))),node(:br,arguments:[:find]))]]),
         set(:p,call('alloc',i32(24))),node(:memory_fill,get(:p),i32(0),i32(24)),
         store(get(:p),global('vm_backref_frames')),store(get(:p),get(:frame),4),store(get(:p),get(:frame),12),
         put_global('vm_backref_frames',get(:p)),get(:p)]
      end
      def special
        out=[set(:value,call('vm_backref_get',get(:frame))),
          branch(node(:i32_or,node(:i64_eqz,get(:value)),node(:i32_eq,get(:name),symbol('$~'))),node(:return,i32(0),get(:value),i64(0))),
          set(:method,symbol('__group')),set(:argc,i32(1))]
        (1..9).each { |n| out<<branch(node(:i32_eq,get(:name),symbol("$#{n}")),set(:index,i32(n))) }
        {'$`'=>'__pre_match',"$'"=>'__post_match','$+'=>'__last_group'}.each do |name,method|
          out<<branch(node(:i32_eq,get(:name),symbol(name)),set(:method,symbol(method)),set(:argc,i32(0)))
        end
        out+[set(:args,call('alloc',i32(8))),
          store(get(:args),node(:i64_or,node(:i64_shl,node(:i64_extend_i32_u,get(:index)),i64(3)),i64(1)),0,:i64),
          call('vm_send',get(:value),get(:method),get(:args),get(:argc),get(:frame),i64(0))]
      end
    end
    class BackrefWatWriter < SharedFrameWatWriter
      def globals
        Backref.globals.map { |g| "(global $#{g.id} (mut #{g.type}) (#{g.type}.const #{g.value}))" }.join("\n")
      end
    end
  end
end
