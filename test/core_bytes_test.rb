# frozen_string_literal: true
require 'minitest/autorun'
require 'tmpdir'
require 'open3'
require_relative '../lib/chiburu/core'

class CoreBytesTest < Minitest::Test
  SOURCE = <<~RUBY_SOURCE
    def unused(unused_arg)
      unique_unused_method(unused_arg)
    end
    def kept(named_arg, &named_block)
      begin
        [named_arg].map { |nested_local| named_block.call(nested_local) }
      rescue StandardError
        named_arg
      ensure
        named_arg
      end
    end
  RUBY_SOURCE

  def fixture
    Dir.mktmpdir do |dir|
      source = File.join(dir, 'core.rb')
      bytecode = File.join(dir, 'iteration-enumerable.mrb')
      File.write(source, SOURCE)
      _, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o', bytecode, source)
      assert status.success?, error
      original = Chiburu::Rite.new(File.binread(bytecode))
      generated = Chiburu::Core.render(bytecode)
      yield dir, original, generated
    end
  end

  def compile(dir, generated, selected, metadata:)
    source = File.join(dir, 'packed.rs')
    binary = File.join(dir, 'packed')
    output = File.join(dir, 'packed.mrb')
    File.write(source, <<~RUST)
      const MAX_PROGRAM:usize=16384;
      type IrepId=u16;
      struct Irep {code:u32,ilen:u32,pool_pos:u32,sym_pos:u32,catch_pos:u32,plen:u16,slen:u16,clen:u8,nregs:u8,rlen:u8,subtree_end:IrepId}
      #{generated.fetch(:rust)}
      fn main(){
        std::fs::write(std::env::args().nth(1).unwrap(),ITER_BYTES).unwrap();
        for ir in ITER_IREPS {println!("{} {} {} {} {}",ir.code,ir.catch_pos,ir.pool_pos,ir.sym_pos,ir.subtree_end);}
      }
    RUST
    flags = selected.flat_map { |i| ['--cfg', "chiburu_core_#{i}"] }
    flags += ['--cfg', 'op_proc_parameters'] if metadata
    _, error, status = Open3.capture3(ENV.fetch('RUSTC', 'rustc'), '--edition', '2024', '-A', 'warnings', *flags, source, '-o', binary)
    assert status.success?, error
    offsets, error, status = Open3.capture3(binary, output)
    assert status.success?, error
    [Chiburu::Rite.new(File.binread(output)), offsets.lines.map { |line| line.split.map(&:to_i) }]
  end

  def test_selected_bytes_offsets_catches_children_and_lvar
    fixture do |dir, original, generated|
      graph = JSON.parse(generated.fetch(:calls))
      selected = [1, *graph.fetch(1).fetch('children')]
      assert selected.size > 1, 'fixture must include a nested IREP'
      assert original.records.drop(1).any? { |r| r[:clen] > 0 }, 'fixture must include catches'
      [false, true].each do |metadata|
        packed, offsets = compile(dir, generated, selected, metadata: metadata)
        assert_equal selected.size + 1, packed.records.size
        assert_equal packed.bytes.bytesize, packed.u32(8)
        assert_operator packed.bytes.bytesize, :<, original.bytes.bytesize
        refute_includes packed.bytes, 'unique_unused_method'
        selected.each_with_index do |old_index, new_index|
          before = original.records.fetch(old_index + 1)
          after = packed.records.fetch(new_index + 1)
          assert_equal original.slice(before[:position], before[:size]), packed.slice(after[:position], after[:size])
          code, catches, pool, symbols, subtree = offsets.fetch(new_index)
          assert_equal after[:code] + 16384, code
          assert_equal code + after[:ilen], catches
          assert_equal catches + after[:clen] * 13 + 2, pool
          assert_equal pool + 2, symbols
          last = ([old_index] + graph.fetch(old_index).fetch('children')).max + 1
          assert_equal selected.count { |i| i < last }, subtree
        end
        actual = Chiburu::CoreBytes.new(packed).lvar
        if metadata
          symbols, rows = Chiburu::CoreBytes.new(original).lvar
          assert_equal symbols, actual[0]
          assert_equal selected.map { |i| rows.fetch(i) }, actual[1]
          assert_includes packed.bytes, 'named_arg'
          assert_includes packed.bytes, 'nested_local'
        else
          assert_nil actual
        end
      end
    end
  end

  def test_empty_and_full_selection
    fixture do |dir, original, generated|
      [[], (0...original.records.size - 1).to_a].each do |selected|
        packed, offsets = compile(dir, generated, selected, metadata: false)
        assert_equal selected.size, offsets.size
        assert_equal selected.size + 1, packed.records.size
        assert_equal 60, packed.bytes.bytesize if selected.empty?
      end
    end
  end
end
