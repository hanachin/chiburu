require_relative '../lib/chiburu/rack_entry'
# frozen_string_literal: true
require 'minitest/autorun'
require 'tempfile'
require 'open3'
require_relative '../lib/chiburu/features'

class ConstantSelectionTest < Minitest::Test
  def features(source)
    Tempfile.create(['constant-selection', '.rb']) do |file|
      file.write(source); file.flush
      bytes, error, status = Open3.capture3(ENV.fetch('MRBC','mrbc'), '-o-', file.path)
      raise error unless status.success?
      Chiburu::Features.new(bytes)
    end
  end

  def test_class_constants_do_not_require_kernel_conversions
    selected = features('Array; Hash; String; Integer; Float')
    %w[Array Hash String Integer Float].each { |name| assert selected.rite.constant_only_symbol?(name), name }
    Chiburu::Features::KERNEL_CONVERSION_CORE_FEATURES.values.each { |flag| refute_includes selected.extra, flag }
    refute_includes selected.extra, 'op_object_ext'
  end

  def test_namespaced_constant_read
    selected = features('Object::String')
    assert selected.rite.constant_only_symbol?('String')
    Chiburu::Features::KERNEL_CONVERSION_CORE_FEATURES.values.each { |flag| refute_includes selected.extra, flag }
  end

  def test_template_class_references_do_not_keep_kernel_conversions
    root = File.expand_path('..', __dir__)
    source = Chiburu::RackEntry.combine(File.read(File.join(root, 'runtime/rack.rb')), File.read(File.join(root, 'app/template.rb')))
    selected = features(source)
    flags = selected.configuration(File.join(root,'runtime'),host_bridge:true,real_host:true,error_details:true)
    Chiburu::Features::KERNEL_CONVERSION_CORE_FEATURES.values.each { |flag| refute_includes flags, flag }
  end

  def test_direct_conversion_and_literal_send_remain
    ['String(42)', '__send__(:String,42)', 'send("String",42)', 'method(:String).call(42)'].each do |source|
      selected = features(source)
      refute selected.rite.constant_only_symbol?('String'), source
      assert_includes selected.extra, 'chiburu_core_225', source
      (Chiburu::Features::KERNEL_CONVERSION_CORE_FEATURES.values - ['chiburu_core_225']).each { |flag| refute_includes selected.extra, flag, source }
    end
  end

  def test_direct_kernel_conversions_use_individual_core_roots
    roots = Chiburu::Features::KERNEL_CONVERSION_CORE_FEATURES
    roots.each do |name, expected|
      selected = features("#{name}(nil)").extra
      assert_includes selected, expected, name
      (roots.values - [expected]).each { |flag| refute_includes selected, flag, name }
    end
  end

  def test_sprintf_keeps_only_numeric_kernel_conversion_roots
    selected = features('sprintf("%d %f", 1, 2.0)').extra
    assert_includes selected, 'chiburu_core_226'
    assert_includes selected, 'chiburu_core_227'
    %w[chiburu_core_223 chiburu_core_224 chiburu_core_225].each { |flag| refute_includes selected, flag }
  end

  def test_pool_strings_and_symbols_are_not_mistaken_for_constants
    ['String; "String"', 'String; :String'].each do |source|
      refute features(source).rite.constant_only_symbol?('String'), source
    end
  end

  def test_definitions_and_aliases_are_conservative
    ['def String(x); x; end; String', 'class C; def String(x); x; end; alias Other String; end; String', 'def self.String(x); x; end; String'].each do |source|
      assert_includes features(source).extra, 'chiburu_core_225', source
    end
  end

  def test_unknown_lookup_and_method_lists_keep_conversions
    ['Integer; send(name,"42")', 'Integer; method(name)', 'Integer; respond_to?(name)', 'Integer; methods'].each do |source|
      selected = features(source).extra
      Chiburu::Features::KERNEL_CONVERSION_CORE_FEATURES.values.each { |flag| assert_includes selected, flag, source }
    end
  end

  def test_literal_unrelated_query_does_not_restore_conversions
    selected = features('Integer; body.respond_to?(:each)')
    assert_equal 'each', selected.rite.calls.last[:dynamic_name]
    Chiburu::Features::KERNEL_CONVERSION_CORE_FEATURES.values.each { |flag| refute_includes selected.extra, flag }
  end

  def test_extended_operands_fall_back
    source = (0..260).map { |i| "Const#{i}" }.join(';') + '; Integer'
    selected = features(source)
    assert selected.rite.names.any? { |name| name.start_with?('EXT') }
    refute selected.rite.constant_only_symbol?('Integer')
    assert_includes selected.extra, 'chiburu_core_226'
  end

  def test_dce_unused_constant_entry_does_not_restore_kernel_conversion
    require_relative '../lib/chiburu/focus/type_dce'
    rite = features('Array; def removed_check; Array; end').rite
    record = rite.records.fetch(1)
    reads = rite.send(:instructions_for, record).select { |ins| ins[:name] == 'GETCONST' }
    refute_empty reads
    # Use the same in-place rewrite as focus: remove the read, retain its table.
    bytes = rite.bytes.dup
    reads.each do |ins|
      width = Chiburu::FocusTypeDCE.instruction_width(rite, record, ins[:pc])
      width.times { |offset| bytes.setbyte(ins[:pc] + offset, Chiburu::FocusTypeDCE.opcode('NOP')) }
    end
    context = {closed_world: true, builtin_method_table_stable: true}
    context = context.merge(used_symbols_only: true)
    selected = Chiburu::Features.new(bytes, type_context: context)
    assert selected.rite.symbol?('Array')
    assert selected.rite.constant_only_symbol?('Array')
    refute_includes selected.extra, 'chiburu_core_223'
    captured = Chiburu::Features.new(bytes, type_context: context.merge(extra_symbols: ['Array']))
    refute captured.rite.constant_only_symbol?('Array')
    assert_includes captured.extra, 'chiburu_core_223'
  end
end
