# frozen_string_literal: true
# WIT values are lowered to typed instructions, never to Ruby codec methods.
# These synchronous codecs call no Ruby methods. State is private to one Wasm
# instance; the Host call occurs only after encoding, and decoding starts after
# it resumes. The public entry and JS binding enforce one request/no reentry.
require 'digest'
module ChiburuWIT
  class NativeCodecIR
    LIMIT=1_048_576
    attr_reader :fields, :types
    def initialize(generator, operations, application_contract)
      @gen=generator;@fields=[];@types={};@generated={};@keys={}
      helpers
      operations.each { |op| operation(op) }
      regexp_split_tuple if operations.any?{|op|op['id']=='wit_regexp_split'}
      app=application_contract.operations.fetch(0)
      application('decode',app['params'].fetch('request'))
      application('encode',app['result']['args'].fetch(0))
    end
    def n(op,*args,children:[],bodies:[]) = WireIR.n(op,*args,children:children,bodies:bodies)
    def c(x) = n(:i32_const,x)
    def q(x) = n(:i64_const,x)
    def get(x) = n(:local_get,x)
    def set(x,v) = n(:local_set,x,children:[v])
    def gg(x) = n(:global_get,'wit_codec_'+x)
    def gs(x,v) = n(:global_set,'wit_codec_'+x,children:[v])
    def call(x,*args) = n(:call,x,children:args)
    def op(x,*args) = n(x,children:args)
    def add(a,b) = op(:i32_add,a,b)
    def mul(a,b) = op(:i32_mul,a,b)
    def ptr(v) = op(:i32_wrap_i64,v)
    def load(p,offset=0) = n(:i32_load,offset,4,children:[p])
    def load64(p,offset=0) = n(:i64_load,offset,8,children:[p])
    def store(p,v,offset=0) = n(:i32_store,offset,4,children:[p,v])
    def store64(p,v,offset=0) = n(:i64_store,offset,8,children:[p,v])
    def cond(test,yes,no=nil)
      n(:if,children:[test],bodies:no ? [yes,no] : [yes])
    end
    def ret(*values) = n(:return,children:values)
    def fail_if(test,code,decode:false)
      cond(test,[gs('error',c(code)),ret(*(decode ? [q(0)] : []))])
    end
    def check_error(decode:false) = cond(gg('error'),[ret(*(decode ? [q(0)] : []))])
    def kind(v,k) = op(:i32_eq,call('vm_kind',v),c(k))
    def loop_n(body)
      [set('i',c(0)),n(:block,'done',bodies:[[n(:loop,'items',bodies:[[
        n(:br_if,'done',children:[op(:i32_ge_u,get('i'),get('n'))]),*body,
        set('i',add(get('i'),c(1))),n(:br,'items')]])]])]
    end
    def function(id,params,results,locals,body)
      @fields << WireIR.function(id,params,results,locals,body)
    end
    def key(text)
      @keys[text] ||= [@gen.blob(text.b),text.bytesize]
    end
    def helpers
      %w[error base size capacity cursor end].each do |name|
        @fields << IR::AssemblyField.new(:global,IR::Global.new(id:'wit_codec_'+name,type: :i32,mutable:true,value:0))
      end
      function('wit_codec_reset',[],[],[],[gs('error',c(0)),gs('size',c(0)),gs('capacity',c(0)),gs('base',c(0))])
      function('wit_codec_reserve',[['n','i32']],['i32'],[['need','i32'],['cap','i32'],['p','i32']], [
        cond(op(:i32_gt_u,get('n'),op(:i32_sub,c(LIMIT),gg('size'))),[gs('error',c(2)),ret(c(0))]),
        set('need',add(gg('size'),get('n'))),
        cond(op(:i32_gt_u,get('need'),gg('capacity')),[
          set('cap',gg('capacity')),cond(op(:i32_eqz,get('cap')),[set('cap',c(64))]),
          n(:loop,'grow',bodies:[[cond(op(:i32_lt_u,get('cap'),get('need')),[set('cap',mul(get('cap'),c(2))),n(:br,'grow')])]]),
          set('p',call('alloc',get('cap'))),op(:memory_copy,get('p'),gg('base'),gg('size')),
          gs('base',get('p')),gs('capacity',get('cap'))]),
        set('p',add(gg('base'),gg('size'))),gs('size',get('need')),get('p')])
      function('wit_codec_take',[['n','i32']],['i32'],[['p','i32']], [
        cond(op(:i32_or,op(:i32_gt_u,get('n'),c(LIMIT)),op(:i32_gt_u,get('n'),op(:i32_sub,gg('end'),gg('cursor')))),[gs('error',c(3)),ret(c(0))]),
        set('p',gg('cursor')),gs('cursor',add(gg('cursor'),get('n'))),get('p')])
      function('wit_codec_utf8',[['p','i32'],['n','i32']],['i32'],[['cp','i32'],['step','i32']], [
        n(:block,'done',bodies:[[n(:loop,'scan',bodies:[[
          n(:br_if,'done',children:[op(:i32_eqz,get('n'))]),call('vm_utf8_decode',get('p'),get('n')),
          n(:local_set,'step'),n(:local_set,'cp'),cond(op(:i32_lt_s,get('cp'),c(0)),[ret(c(0))]),
          set('p',add(get('p'),get('step'))),set('n',op(:i32_sub,get('n'),get('step'))),n(:br,'scan')]])]]),c(1)])
      # Record lookup compares exact byte-string field names, not Ruby equality
      # or overridden Hash methods. Schema validation is a boundary operation.
      function('wit_codec_field',[['v','i64'],['key','i32'],['length','i32']],['i64'],
        [['i','i32'],['n','i32'],['p','i32'],['k','i64']], [
          set('n',load(ptr(get('v')),32)),set('p',load(ptr(get('v')),40)),
          *loop_n([set('k',load64(add(get('p'),mul(get('i'),c(16))))),
            cond(kind(get('k'),1),[cond(op(:i32_eq,load(ptr(get('k')),32),get('length')),[
              cond(call('bytes_equal',call('vm_string_data',get('k')),get('key'),get('length')),
                [ret(load64(add(get('p'),mul(get('i'),c(16))),8))])])])]),
          gs('error',c(3)),q(0)])
      body=[cond(op(:i32_eq,gg('error'),c(1)),[ret(c(1),call('vm_error',c(@gen.send(:type_error_class))),q(0))]),
        cond(op(:i32_eq,gg('error'),c(2)),[ret(c(1),call('vm_error',c(@gen.send(:cid,'RangeError'))),q(0))]),
        ret(c(1),call('vm_error',c(@gen.send(:argument_error_class))),q(0))]
      function('wit_codec_failure',[],%w[i32 i64 i64],[],body)
    end
    def type(t,direction)
      digest=Digest::SHA256.hexdigest(JSON.generate(t))[0,16]
      id="wit_codec_#{direction}_#{digest}"
      return id if @generated[id]
      @generated[id]=true;@types[id]={'direction'=>direction,'type'=>t}
      direction=='encode' ? encoder(id,t) : decoder(id,t)
      id
    end
    def encoder(id,t)
      v=get('v');p=get('p');body=[];kind=t.fetch('kind')
      if %w[u8 u32 s32 s64].include?(kind)
        bytes={'u8'=>1,'u32'=>4,'s32'=>4,'s64'=>8}.fetch(kind)
        lo,hi={'u8'=>[0,255],'u32'=>[0,4294967295],'s32'=>[-2147483648,2147483647],'s64'=>[-(1<<60),(1<<60)-1]}.fetch(kind)
        body << fail_if(op(:i64_ne,op(:i64_and,v,q(7)),q(1)),1)
        body << set('number',op(:i64_shr_s,v,q(3)))
        body << fail_if(op(:i32_or,op(:i64_lt_s,get('number'),q(lo)),op(:i64_gt_s,get('number'),q(hi))),2)
        body += [set('p',call('wit_codec_reserve',c(bytes))),check_error,
          n({1=>:i64_store8,4=>:i64_store32,8=>:i64_store}.fetch(bytes),0,bytes,children:[p,get('number')])]
      elsif kind=='f64'
        body += [fail_if(op(:i32_eqz,call('vm_is_numeric',v)),1),set('p',call('wit_codec_reserve',c(8))),check_error,
          n(:f64_store,0,8,children:[p,call('vm_number',v)])]
      elsif kind=='bool'
        body += [fail_if(op(:i32_and,op(:i64_ne,v,q(2)),op(:i64_ne,v,q(6))),1),
          set('p',call('wit_codec_reserve',c(1))),check_error,n(:i32_store8,0,1,children:[p,op(:i64_eq,v,q(6))])]
      elsif kind=='string' || (kind=='list' && t['args'][0]['kind']=='u8')
        body += [fail_if(op(:i32_eqz,kind(v,1)),1),set('n',load(ptr(v),32)),
          fail_if(op(:i32_gt_u,get('n'),c(LIMIT)),2)]
        body << fail_if(op(:i32_eqz,call('wit_codec_utf8',call('vm_string_data',v),get('n'))),3) if kind=='string'
        body += [set('p',call('wit_codec_reserve',add(c(4),get('n')))),check_error,store(p,get('n')),
          op(:memory_copy,add(p,c(4)),call('vm_string_data',v),get('n'))]
      elsif kind=='list'
        child=type(t['args'][0],'encode')
        body += [fail_if(op(:i32_eqz,kind(v,2)),1),set('n',load(ptr(v),32)),fail_if(op(:i32_gt_u,get('n'),c(4096)),2),
          set('p',call('wit_codec_reserve',c(4))),check_error,store(p,get('n')),
          *loop_n([call(child,load64(add(call('vm_array_data',v),mul(get('i'),c(8))))),check_error])]
      elsif kind=='option'
        child=type(t['args'][0],'encode')
        body += [set('p',call('wit_codec_reserve',c(1))),check_error,
          n(:i32_store8,0,1,children:[p,op(:i64_ne,v,q(0))]),cond(op(:i64_ne,v,q(0)),[call(child,v)])]
      elsif kind=='record'
        body += [fail_if(op(:i32_eqz,kind(v,3)),1),fail_if(op(:i32_ne,load(ptr(v),32),c(t['fields'].length)),3)]
        t['fields'].each do |name,child|
          address,length=key(name)
          body += [set('item',call('wit_codec_field',v,c(address),c(length))),check_error,call(type(child,'encode'),get('item')),check_error]
        end
      else raise "unsupported native WIT encode #{kind}"
      end
      function(id,[['v','i64']],[],[['p','i32'],['n','i32'],['i','i32'],['number','i64'],['item','i64']],body)
    end
    def decoder(id,t)
      body=[];k=t.fetch('kind');p=get('p');v=get('v')
      if %w[u8 u32 s32 s64 f64 bool].include?(k)
        bytes={'u8'=>1,'u32'=>4,'s32'=>4,'s64'=>8,'f64'=>8,'bool'=>1}.fetch(k)
        body += [set('p',call('wit_codec_take',c(bytes))),check_error(decode:true)]
        if k=='f64'
          body << ret(call('vm_box_float',n(:f64_load,0,8,children:[p])))
        elsif k=='bool'
          body += [set('n',n(:i32_load8_u,0,1,children:[p])),fail_if(op(:i32_gt_u,get('n'),c(1)),3,decode:true),ret(op(:select,q(6),q(2),get('n')))]
        else
          value=n({'u8'=>:i64_load8_u,'u32'=>:i64_load32_u,'s32'=>:i64_load32_s,'s64'=>:i64_load}.fetch(k),0,bytes,children:[p])
          body << set('v',value)
          if k=='s64'
            body << fail_if(op(:i32_or,op(:i64_lt_s,v,q(-(1<<60))),op(:i64_gt_s,v,q((1<<60)-1))),2,decode:true)
          end
          body << ret(call('vm_tag_int',v))
        end
      elsif k=='string' || k=='list'
        body += [set('p',call('wit_codec_take',c(4))),check_error(decode:true),set('n',load(p))]
        if k=='string' || t['args'][0]['kind']=='u8'
          body += [set('p',call('wit_codec_take',get('n'))),check_error(decode:true)]
          body << fail_if(op(:i32_eqz,call('wit_codec_utf8',p,get('n'))),3,decode:true) if k=='string'
          body << ret(call('string_copy',p,get('n')))
        else
          child=type(t['args'][0],'decode')
          body += [fail_if(op(:i32_gt_u,get('n'),c(4096)),3,decode:true),set('v',call('new_array',get('n'))),
            *loop_n([set('item',call(child)),check_error(decode:true),store64(add(call('vm_array_data',v),mul(get('i'),c(8))),get('item'))]),ret(v)]
        end
      elsif k=='option'
        child=type(t['args'][0],'decode')
        body += [set('p',call('wit_codec_take',c(1))),check_error(decode:true),set('n',n(:i32_load8_u,0,1,children:[p])),
          fail_if(op(:i32_gt_u,get('n'),c(1)),3,decode:true),cond(op(:i32_eqz,get('n')),[ret(q(0))]),ret(call(child))]
      elsif k=='record'
        body << set('v',call('new_hash',c(t['fields'].length)))
        t['fields'].each_with_index do |(name,child),index|
          address,length=key(name)
          body += [set('item',call(type(child,'decode'))),check_error(decode:true),
            set('key',call('string_copy',c(address),c(length))),
            store(ptr(get('key')),op(:i32_or,load(ptr(get('key')),4),c(1)),4),
            store64(add(load(ptr(v),40),c(index*16)),get('key')),
            store64(add(load(ptr(v),40),c(index*16)),get('item'),8)]
        end
        body << ret(v)
      else raise "unsupported native WIT decode #{k}"
      end
      function(id,[],['i64'],[['p','i32'],['n','i32'],['i','i32'],['v','i64'],['item','i64'],['key','i64']],body)
    end
    def public_error = cond(gg('error'),[ret(call('wit_codec_failure'))])
    # Transfer the completed private buffer into the existing external String
    # representation. reset/reserve never reuse it after this ownership move.
    # Preserve string_copy's length trap and return a mutable, unshared String.
    def owned_buffer_string
      [cond(op(:i32_gt_u,gg('size'),c(1_048_520)),[n(:unreachable)]),
       set('p',call('alloc',c(48))),call('init_header',get('p'),c(1),c(16)),
       store(get('p'),c(2),4),store(get('p'),gg('size'),32),
       store(get('p'),gg('size'),36),store(get('p'),gg('base'),40),
       gs('base',c(0)),gs('size',c(0)),gs('capacity',c(0)),
       ret(c(0),op(:i64_extend_i32_u,get('p')),q(0))]
    end
    # Native String#split consumes a tuple, while the WIT contract uses records.
    # The conversion is structural and never re-enters Ruby dispatch.
    def regexp_split_tuple
      fields_at,fields_n=key('fields');last_at,last_n=key('last-match')
      start_at,start_n=key('start');end_at,end_n=key('end')
      body=[call('wit_regexp_split_guest',get('argv')),n(:local_set,'target'),n(:local_set,'state'),n(:local_set,'status'),
        cond(get('status'),[ret(get('status'),get('state'),get('target'))]),
        set('spans',call('wit_codec_field',get('state'),c(last_at),c(last_n))),
        cond(op(:i64_ne,get('spans'),q(0)),[
          set('n',load(ptr(get('spans')),32)),set('spans_out',call('new_array',get('n'))),
          *loop_n([set('span',load64(add(call('vm_array_data',get('spans')),mul(get('i'),c(8))))),
            cond(op(:i64_ne,get('span'),q(0)),[
              set('pair',call('new_array',c(2))),
              store64(call('vm_array_data',get('pair')),call('wit_codec_field',get('span'),c(start_at),c(start_n))),
              store64(call('vm_array_data',get('pair')),call('wit_codec_field',get('span'),c(end_at),c(end_n)),8),
              set('span',get('pair'))]),
            store64(add(call('vm_array_data',get('spans_out')),mul(get('i'),c(8))),get('span'))])]),
        set('out',call('new_array',c(2))),
        store64(call('vm_array_data',get('out')),call('wit_codec_field',get('state'),c(fields_at),c(fields_n))),
        store64(call('vm_array_data',get('out')),get('spans_out'),8),public_error,ret(c(0),get('out'),q(0))]
      function('wit_regexp_split_tuple_guest',[['argv','i32']],%w[i32 i64 i64],
        [['status','i32'],['n','i32'],['i','i32']]+%w[target state spans spans_out span pair out].map{|name|[name,'i64']},body)
    end
    def decode_result(t)
      [set('v',call(type(t,'decode'))),public_error,
        cond(op(:i32_ne,gg('cursor'),gg('end')),[gs('error',c(3)),ret(call('wit_codec_failure'))]),ret(c(0),get('v'),q(0))]
    end
    def operation(operation)
      body=[call('wit_codec_reset')]
      operation['params'].each_value.with_index do |t,index|
        body += [call(type(t,'encode'),load64(add(get('argv'),c(index*8)))),public_error]
      end
      body += [call(operation['id'],gg('base'),gg('size')),n(:local_set,'length'),n(:local_set,'p'),n(:local_set,'status'),
        cond(op(:i32_or,op(:i32_gt_u,get('length'),c(LIMIT)),op(:i64_gt_u,op(:i64_add,op(:i64_extend_i32_u,get('p')),op(:i64_extend_i32_u,get('length'))),op(:i64_mul,op(:i64_extend_i32_u,n(:memory_size)),q(65536)))),[n(:unreachable)]),
        cond(op(:i32_eq,get('status'),c(1)),[ret(c(1),WireIR.host_exception(@gen,call('string_copy',get('p'),get('length'))),q(0))]),
        cond(op(:i32_ne,get('status'),c(0)),[n(:unreachable)]),gs('cursor',get('p')),gs('end',add(get('p'),get('length'))),
        *decode_result(operation['result']['args'][0])]
      function(operation['id']+'_guest',[['argv','i32']],%w[i32 i64 i64],[['p','i32'],['length','i32'],['status','i32'],['v','i64']],body)
    end
    def application(direction,t)
      body=[call('wit_codec_reset'),set('v',load64(get('argv')))]
      if direction=='decode'
        body += [cond(op(:i32_eqz,kind(get('v'),1)),[gs('error',c(1)),ret(call('wit_codec_failure'))]),
          gs('cursor',call('vm_string_data',get('v'))),gs('end',add(gg('cursor'),load(ptr(get('v')),32))),*decode_result(t)]
      else
        body += [call(type(t,'encode'),get('v')),public_error,*owned_buffer_string]
      end
      function('wit_app_'+direction+'_guest',[['argv','i32']],%w[i32 i64 i64],[['v','i64'],['p','i32']],body)
    end
  end
end
