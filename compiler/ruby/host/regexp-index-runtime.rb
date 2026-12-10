# frozen_string_literal: true
module ChiburuWIT
  # Complete the Regexp form of the linked String#index body. Normal method
  # lookup has already resolved the receiver, visibility and method owner.
  module RegexpIndexRuntime
    extend self
    W=WireIR

    def apply(fields,gen)
      snapshot=gen.instance_variable_get(:@snapshot)
      methods=snapshot.fetch('core_methods',{})
      ids=%w[String#index Regexp#__search MatchData#begin].map{|name|methods[name]}
      classes=%w[String Regexp MatchData].map{|name|gen.send(:cid,name)}
      symbols=gen.instance_variable_get(:@symbol_ids)
      names=%w[__search begin].map{|name|symbols[name]}
      return fields unless ids.all? && classes.all?(&:positive?) && names.all?
      entry=fields.find{|field|field.definition&.id=='vm_object_exec_method' && field.style==:native}
      raise 'Regexp index requires native method dispatch' unless entry
      record=entry.value
      params=%w[id self args argc block owner name body]
      raise 'native method dispatch signature changed' unless record.fetch('params').map(&:first)==params
      call=W.ret(W.call('wit_regexp_index',W.get('self'),W.get('args'),W.get('argc')))
      # A packed or coerced argument remains with the original Ruby body.
      offset=W.n(:i64_load,8,8,children:[W.get('args')])
      check_offset=W.branch(eq(W.get('argc'),W.c(2)),[
        W.branch(W.n(:i64_eq,children:[W.n(:i64_and,children:[offset,W.c64(7)]),W.c64(1)]),[call])
      ])
      regexp=W.n(:i64_load,0,8,children:[W.get('args')])
      string=W.get('self')
      flags=W.load(W.n(:i32_wrap_i64,children:[string]),4)
      mode=W.n(:i32_and,children:[flags,W.c(12)])
      byte_compatible=W.n(:i32_or,children:[W.n(:i32_ne,children:[mode,W.c(4)]),W.call('vm_string_ascii',string)])
      linked=both(eq(W.get('id'),W.c(ids[0])),eq(W.get('owner'),W.c(classes[0])))
      prelude=W.branch(both(linked,eq(W.call('vm_kind',string),W.c(1))),[
        W.branch(both(W.n(:i32_ge_u,children:[W.get('argc'),W.c(1)]),W.n(:i32_le_u,children:[W.get('argc'),W.c(2)])),[
          W.branch(both(byte_compatible,eq(W.call('vm_class',regexp),W.c(classes[1]))),[
            W.branch(eq(W.get('argc'),W.c(1)),[call]),check_offset])
        ])
      ])
      fields.map{|field|field.equal?(entry) ? IR::AssemblyField.new(:native,record.merge('body'=>[prelude]+record.fetch('body'))) : field}+
        [helper(ids,classes,names)]
    end

    def eq(a,b) = W.n(:i32_eq,children:[a,b])
    def both(a,b) = W.n(:i32_and,children:[a,b])
    def store(pointer,n,value) = W.n(:i64_store,n,8,children:[pointer,value])
    def load(pointer,n) = W.n(:i64_load,n,8,children:[pointer])

    def result_nodes(value='result')
      [W.n(:local_set,'target'),W.n(:local_set,value),W.n(:local_set,'status'),
       W.branch(W.get('status'),[W.ret(W.get('status'),W.get(value),W.get('target'))])]
    end

    def helper(ids,classes,names)
      argv=W.get('argv')
      exec=lambda do |index,receiver,argc|
        W.call('vm_object_exec_method',W.c(ids[index+1]),receiver,argv,W.c(argc),W.c64(0),
          W.c(classes[index+1]),W.c(names[index]),W.c64(0))
      end
      body=[W.set('argv',W.call('alloc',W.c(16))),store(argv,0,W.get('self')),store(argv,8,W.c64(1)),
        W.branch(eq(W.get('argc'),W.c(2)),[store(argv,8,load(W.get('args'),8))]),
        exec.call(0,load(W.get('args'),0),2),*result_nodes('match'),
        W.call('vm_backref_set',W.n(:global_get,'vm_current_frame'),W.get('match')),*result_nodes,
        W.branch(W.n(:i64_eqz,children:[W.get('match')]),[W.ret(W.c(0),W.c64(0),W.c64(0))]),
        store(argv,0,W.c64(1)),exec.call(1,W.get('match'),1)]
      W.function('wit_regexp_index',%w[self args argc].zip(%w[i64 i32 i32]),%w[i32 i64 i64],
        %w[argv status match result target].zip(%w[i32 i32 i64 i64 i64]),body)
    end
  end
end
