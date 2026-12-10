# frozen_string_literal: true
require_relative 'wire_ir'
module ChiburuWIT
  # Private acceleration index. The canonical 24-byte records, their linked
  # list, parent/owner fields and MatchData slots retain the original layout.
  module BackrefIndex
    extend self
    def apply(fields)
      matches=fields.select{|f|f.definition.is_a?(IR::Function) && f.definition.id=='vm_backref_record'}
      raise 'unexpected backref producer' unless matches.length==1 && matches[0].style==:shared && matches[0].value.instance_of?(IR::Backref)
      extras=%w[wit_backref_index wit_backref_capacity wit_backref_count].map do |id|
        IR::AssemblyField.new(:global,IR::Global.new(id:id,type: :i32,mutable:true,value:0))
      end
      fields.map{|f|f.equal?(matches[0]) ? lookup : f}+extras
    end
    def lookup
      w=WireIR
      get=->(x){w.get(x)};c=->(x){w.c(x)}
      op=->(name,*xs){w.n(name,children:xs)}
      global=->(x){w.n(:global_get,x)}
      put=->(x,v){w.n(:global_set,x,children:[v])}
      load=->(p,offset=0){w.load(p,offset)}
      store=->(p,v,offset=0){w.n(:i32_store,offset,4,children:[p,v])}
      address=-> {op.call(:i32_add,get.call('table'),op.call(:i32_shl,get.call('slot'),c.call(2)))}
      hash=->(key){op.call(:i32_and,op.call(:i32_mul,op.call(:i32_shr_u,key,c.call(3)),c.call(-1640531535)),op.call(:i32_sub,get.call('capacity'),c.call(1)))}
      advance=w.set('slot',op.call(:i32_and,op.call(:i32_add,get.call('slot'),c.call(1)),op.call(:i32_sub,get.call('capacity'),c.call(1))))
      rehash=[w.set('record',global.call('vm_backref_frames')),
        w.n(:block,'rehash_done',bodies:[[w.n(:loop,'rehash',bodies:[[
          w.n(:br_if,'rehash_done',children:[op.call(:i32_eqz,get.call('record'))]),
          w.set('slot',hash.call(load.call(get.call('record'),4))),
          w.n(:block,'empty',bodies:[[w.n(:loop,'probe',bodies:[[
            w.n(:br_if,'empty',children:[op.call(:i32_eqz,load.call(address.call))]),advance,w.n(:br,'probe')]])]]),
          store.call(address.call,get.call('record')),
          w.set('record',load.call(get.call('record'))),w.n(:br,'rehash')]])]])]
      resize=[w.branch(op.call(:i32_ge_u,get.call('capacity'),c.call(134217728)),[w.n(:unreachable)]),
        w.set('capacity',op.call(:i32_shl,get.call('capacity'),c.call(1))),
        w.branch(op.call(:i32_eqz,get.call('capacity')),[w.set('capacity',c.call(1024))]),
        w.set('table',w.call('alloc',op.call(:i32_shl,get.call('capacity'),c.call(2)))),
        w.n(:memory_fill,children:[get.call('table'),c.call(0),op.call(:i32_shl,get.call('capacity'),c.call(2))]),
        *rehash,put.call('wit_backref_index',get.call('table')),put.call('wit_backref_capacity',get.call('capacity'))]
      create=[w.set('record',w.call('alloc',c.call(24))),
        w.n(:memory_fill,children:[get.call('record'),c.call(0),c.call(24)]),
        store.call(get.call('record'),global.call('vm_backref_frames')),
        store.call(get.call('record'),get.call('frame'),4),store.call(get.call('record'),get.call('frame'),12),
        put.call('vm_backref_frames',get.call('record')),store.call(address.call,get.call('record')),
        put.call('wit_backref_count',op.call(:i32_add,global.call('wit_backref_count'),c.call(1))),w.ret(get.call('record'))]
      body=[w.set('table',global.call('wit_backref_index')),w.set('capacity',global.call('wit_backref_capacity')),
        w.branch(op.call(:i32_ge_u,global.call('wit_backref_count'),op.call(:i32_shr_u,get.call('capacity'),c.call(1))),resize),
        w.set('slot',hash.call(get.call('frame'))),
        w.n(:loop,'lookup',bodies:[[
          w.set('record',load.call(address.call)),w.branch(op.call(:i32_eqz,get.call('record')),create),
          w.branch(op.call(:i32_eq,load.call(get.call('record'),4),get.call('frame')),[w.ret(get.call('record'))]),
          advance,w.n(:br,'lookup')]]),w.n(:unreachable)]
      w.function('vm_backref_record',[['frame','i32']],['i32'],%w[record slot table capacity].map{|x|[x,'i32']},body)
    end
  end
end
