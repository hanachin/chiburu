require 'minitest/autorun'
require 'tempfile'
require_relative '../lib/chiburu/micro_core'
class MicroCoreTest < Minitest::Test
  ROOT=File.expand_path('..',__dir__)
  BODY=File.join(ROOT,'runtime/core/micro-array-write.mrb')
  ABI=File.join(ROOT,'runtime/core/micro-array-write-abi.json')
  def altered
    bytes=File.binread(BODY)
    r=Chiburu::Rite.new(bytes)
    yield bytes,r
    Tempfile.create(['micro-invalid','.mrb']) do |f|
      f.binmode;f.write(bytes);f.flush
      assert_raises(RuntimeError){Chiburu::MicroCore.render(f.path,ABI)}
    end
  end
  def test_registered_leaf
    result=Chiburu::MicroCore.render(BODY,ABI)
    assert_includes result[:rust],'const MICRO_IREPS:[Irep;1]'
    assert_includes result[:rust],'MAX_PROGRAM+ITER_BYTES.len()+'
    assert_includes result[:rust],'const MICRO_ARITY: [u8;12]'
  end
  def test_bad_arity
    altered do |b,r|
      i=r.instructions.find{|x|x[:name]=='SSEND'};b.setbyte(i[:pc]+3,15)
    end
  end
  def test_bad_register
    altered do |b,r|
      i=r.instructions.find{|x|x[:name]=='SSEND'};b.setbyte(i[:pc]+1,255)
    end
  end
  def test_bad_symbol
    altered{|b,_|p=b.index('__p_array_frozen');b.setbyte(p,'X'.ord)}
  end
end
