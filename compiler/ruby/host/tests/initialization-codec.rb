require 'minitest/autorun'
require_relative '../initialization_codec'
class InitializationCodecTest < Minitest::Test
 C=ChiburuWIT::InitializationCodec
 def test_valid_nested_values_and_binary
  t={'kind'=>'record','fields'=>{'label'=>{'kind'=>'string'},'data'=>{'kind'=>'list','args'=>[{'kind'=>'u8'}]},'maybe'=>{'kind'=>'option','args'=>[{'kind'=>'s64'}]}}}
  v={'label'=>'沖縄','data'=>"\0\xff".b,'maybe'=>-(1<<60)}
  assert_equal v,C.decode(t,C.encode(t,v))
 end
 def test_rejects_bad_boundary_values
  assert_raises(TypeError){C.encode({'kind'=>'bool'},0)}
  assert_raises(TypeError){C.encode({'kind'=>'u32'},'1')}
  assert_raises(RangeError){C.encode({'kind'=>'u32'},-1)}
  assert_raises(RangeError){C.encode({'kind'=>'s64'},1<<60)}
  assert_raises(ArgumentError){C.encode({'kind'=>'string'},"\xff".b)}
  assert_raises(ArgumentError){C.encode({'kind'=>'record','fields'=>{}},{'x'=>1})}
  assert_raises(RangeError){C.encode({'kind'=>'list','args'=>[{'kind'=>'u8'}]},'x'*1_048_576)}
  assert_raises(ArgumentError){C.decode({'kind'=>'bool'},"\2".b)}
  assert_raises(ArgumentError){C.decode({'kind'=>'u32'},"\0".b)}
  assert_raises(ArgumentError){C.decode({'kind'=>'u8'},"\0\0".b)}
 end
end
