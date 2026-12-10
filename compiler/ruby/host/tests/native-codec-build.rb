# Test harness only: embed typed codec output in the previously verified runtime.
# Production never parses or rewrites WAT.
require 'zlib'
require_relative '../lowering'
base=Zlib::GzipReader.open(File.join(__dir__,'../size-results/wit-size.wat.gz'), &:read)
snapshot=JSON.parse(Zlib::GzipReader.open(File.join(__dir__,'../size-results/wit-size.snapshot.json.gz'), &:read))
heap=Integer(base.match(/\(global \$heap\s+\(mut i32\) \(i32.const (\d+)\)\)/)[1])
generator=Object.new
generator.instance_variable_set(:@cursor,heap)
generator.instance_variable_set(:@data,[])
generator.define_singleton_method(:blob) do |bytes|
  at=@cursor;@data<<[at,bytes];@cursor=(at+bytes.bytesize+7)&~7;at
end
generator.define_singleton_method(:cid){|name|snapshot['classes'].fetch(name).fetch('id')}
generator.define_singleton_method(:type_error_class){cid('TypeError')}
generator.define_singleton_method(:argument_error_class){cid('ArgumentError')}
codec=ChiburuWIT::NativeCodecIR.new(generator,[],ChiburuWIT::APPLICATION_CONTRACT)
types=%w[u8 u32 s32 s64 f64 bool string].to_h{|k|[k,{'kind'=>k}]}
types['bytes']={'kind'=>'list','args'=>[{'kind'=>'u8'}]}
types['list']={'kind'=>'list','args'=>[{'kind'=>'u32'}]}
types['option']={'kind'=>'option','args'=>[{'kind'=>'s64'}]}
types['record']={'kind'=>'record','fields'=>{'x'=>types['u32'],'y'=>types['string']}}
types['nested']={'kind'=>'list','args'=>[{'kind'=>'option','args'=>[types['record']]}]}
types.each do |name,t|
  decode=codec.type(t,'decode');encode=codec.type(t,'encode')
  body=[codec.call('wit_codec_reset'),codec.gs('cursor',codec.get('p')),
    codec.gs('end',codec.add(codec.get('p'),codec.get('n'))),codec.set('v',codec.call(decode)),
    codec.cond(codec.op(:i32_ne,codec.gg('cursor'),codec.gg('end')),[codec.gs('error',codec.c(3))]),
    codec.cond(codec.op(:i32_eqz,codec.gg('error')),[codec.call(encode,codec.get('v'))]),
    codec.gg('error'),codec.gg('base'),codec.gg('size')]
  codec.fields << ChiburuWIT::WireIR.function('test_'+name,[['p','i32'],['n','i32']],%w[i32 i32 i32],[['v','i64']],body,['test_'+name])
  if name=='record'
    body=[codec.call('wit_codec_reset'),codec.gs('cursor',codec.get('p')),
      codec.gs('end',codec.add(codec.get('p'),codec.get('n'))),codec.set('v',codec.call(decode)),
      codec.op(:i32_and,codec.load(codec.ptr(codec.load64(codec.load(codec.ptr(codec.get('v')),40))),4),codec.c(1))]
    codec.fields << ChiburuWIT::WireIR.function('record_key_frozen',[['p','i32'],['n','i32']],['i32'],[['v','i64']],body,['record_key_frozen'])
  end
end
bad={
  'integer_type'=>[types['u32'],codec.q(6),1],
  'integer_range'=>[types['u8'],codec.q(256*8+1),2],
  'negative_unsigned'=>[types['u32'],codec.q(-7),2],
  'bool_type'=>[types['bool'],codec.q(1),1],
  'string_type'=>[types['string'],codec.q(0),1],
  'bytes_type'=>[types['bytes'],codec.call('new_array',codec.c(0)),1],
  'list_type'=>[types['list'],codec.q(0),1],
  'record_type'=>[types['record'],codec.q(0),1],
  'record_fields'=>[types['record'],codec.call('new_hash',codec.c(0)),3]
}
bad.each do |name,(t,value,expected)|
  encode=codec.type(t,'encode')
  codec.fields << ChiburuWIT::WireIR.function('bad_'+name,[],['i32'],[],
    [codec.call('wit_codec_reset'),codec.call(encode,value),codec.gg('error')],['bad_'+name])
end
writer=ChiburuWIT::IR::AssemblyWatWriter.new
codec.fields << ChiburuWIT::WireIR.function('test_reset',[],[],[],[codec.call('wit_codec_reset')],['test_reset'])
codec.fields << ChiburuWIT::WireIR.function('test_reserve',[['n','i32']],%w[i32 i32 i32 i32 i32],[],
  [codec.call('wit_codec_reserve',codec.get('n')),codec.gg('error'),codec.gg('base'),codec.gg('size'),codec.gg('capacity')],['test_reserve'])
codec.fields << ChiburuWIT::WireIR.function('test_finish',[],%w[i32 i64 i64],[['p','i32']],codec.owned_buffer_string,['test_finish'])
codec.fields << ChiburuWIT::WireIR.function('test_copy',[],['i64'],[],[codec.call('string_copy',codec.gg('base'),codec.gg('size'))],['test_copy'])
codec.fields << ChiburuWIT::WireIR.function('test_heap',[],['i32'],[],[codec.n(:global_get,'heap')],['test_heap'])
codec.fields << ChiburuWIT::WireIR.function('test_string_data',[['v','i64']],['i32'],[],[codec.call('vm_string_data',codec.get('v'))],['test_string_data'])
codec.fields << ChiburuWIT::WireIR.function('test_string_share',[['v','i64']],['i64'],[],[codec.call('vm_string_share',codec.get('v'))],['test_string_share'])
codec.fields << ChiburuWIT::WireIR.function('test_string_setbyte',[['v','i64'],['b','i64']],%w[i32 i64 i64],[],
  [codec.call('vm_string_setbyte',codec.get('v'),codec.q(1),codec.get('b'))],['test_string_setbyte'])
extra=codec.fields.map{|f|writer.write_field(f)}.join("\n")
extra+=generator.instance_variable_get(:@data).map{|at,bytes|"\n(data (i32.const #{at}) \"#{bytes.bytes.map{|b|'\\'+b.to_s(16).rjust(2,'0')}.join}\")"}.join
base=base.sub(/\(global \$heap\s+\(mut i32\) \(i32.const \d+\)\)/,"(global $heap (mut i32) (i32.const #{generator.instance_variable_get(:@cursor)}))")
base=base.sub(/\(memory \(export "memory"\) \d+ /,'(memory (export "memory") 64 ')
base=base.rstrip.sub(/\)\z/,extra+"\n)\n")
File.write(ARGV.fetch(0),base)
puts JSON.generate(types:types.keys,codec_functions:codec.types.length)
