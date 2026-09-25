# frozen_string_literal: true
require 'minitest/autorun'
require 'open3'
require_relative '../lib/chiburu/rite'

class TypeVMTest < Minitest::Test
  def rite(source, rbs: nil)
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    Chiburu::Rite.new(bytes, rbs: rbs)
  end

  def test_is_a_branch_refines_receiver
    usage = rite(<<~RUBY).receiver_method_usage
      def guarded(value)
        if value.is_a?(String)
          value.clear
        end
      end
    RUBY

    assert_includes usage[:string], 'clear'
    refute_includes usage[:unknown], 'clear'
  end

  def test_class_case_equal_branch_refines_argument
    usage = rite(<<~RUBY).receiver_method_usage
      def guarded(value)
        raise unless Array === value
        value.clear
      end
    RUBY

    assert_includes usage[:array], 'clear'
    refute_includes usage[:unknown], 'clear'
  end

  def test_control_flow_join_keeps_finite_receiver_union
    usage = rite(<<~RUBY).receiver_method_usage
      flag = Object.new.unknown
      value = flag ? 'text' : []
      value.empty?
    RUBY

    assert_includes usage[:string], 'empty?'
    assert_includes usage[:array], 'empty?'
    refute_includes usage[:unknown], 'empty?'
  end

  def test_rbs_literal_overload_types_cloud_read
    signatures = <<~RBS
      module Host
        def self.read: ("rack://env") -> Hash[String, untyped]
                     | (String) -> untyped
      end
    RBS
    usage = rite(<<~RUBY, rbs: signatures).receiver_method_usage
      module Host
        def self.read(path)
          nil
        end
      end
      env = Host.read("rack://env")
      env["rack.input"] = Object.new
    RUBY

    assert_includes usage[:hash], '[]='
    refute_includes usage[:unknown], '[]='
  end

  def test_regexp_match_rbs_keeps_unguarded_nil_result_conservative
    signatures = File.read(File.expand_path('../sig/chiburu.rbs', __dir__))
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: <<~RUBY)
      module Host
        def self.read(path, args); nil; end
      end
      spans = Host.read('regexp://match/data', [0, 'あ', 0])
      span = spans[0]
      span[1] - span[0]
    RUBY
    raise error unless status.success?
    calls = Chiburu::Rite.new(bytes, rbs: signatures).typed_calls
    assert_includes calls.find { |call| call[:method] == '-' }.fetch(:receiver), :unknown
    result = Chiburu::RbsSignatures.new(signatures).return_types(
      [:'user_class:Host'], 'read',
      [{types: [:string], literal: 'regexp://match/data', literal_known: true}, {types: [:array], literal_known: false}]
    )
    assert_equal %i[array nil], result
  end

  def test_regexp_match_span_ivar_refines_integer_subtraction
    signatures = File.read(File.expand_path('../sig/chiburu.rbs', __dir__))
    raw = rite(<<~RUBY)
      class MatchData
        def initialize(spans); @spans = spans; end
        def [](index)
          span = @spans[index]
          span ? span[1] - span[0] : nil
        end
      end
      MatchData.new([[3, 7]])[0]
    RUBY
    bytes = raw.bytes
    target = raw.records.each_index.find do |index|
      names = raw.send(:instructions_for, raw.records[index]).map { |ins| ins[:name] }
      names.include?('GETIV') && names.include?('SUB')
    end
    refute_nil target
    typed = Chiburu::Rite.new(bytes, rbs: signatures, type_context: {
      call_targets: {[:'user:MatchData', '[]'] => target}, resolve_self: true, closed_world: true
    })
    assert_equal [:integer], typed.typed_calls.find { |call| call[:method] == '-' }.fetch(:receiver)
  end

  def test_regexp_match_rbs_nested_return_refines_guarded_spans
    signatures = File.read(File.expand_path('../sig/chiburu.rbs', __dir__))
    usage = rite(<<~RUBY, rbs: signatures).typed_calls
      module Host
        def self.read(path, args); nil; end
      end
      spans = Host.read('regexp://match/data', [0, 'あ', 0])
      if spans
        span = spans[0]
        span ? span[1] - span[0] : nil
      end
    RUBY
    assert_equal [:integer], usage.find { |call| call[:method] == '-' }.fetch(:receiver)
  end

  def test_rbs_fallback_limits_dynamic_cloud_read_to_host_types
    signatures = <<~RBS
      type host_value = nil | bool | Integer | Float | String | Array[host_value] | Hash[String, host_value]
      module Host
        def self.read: (String) -> host_value
      end
    RBS
    usage = rite(<<~RUBY, rbs: signatures).receiver_method_usage
      module Host
        def self.read(path)
          nil
        end
      end
      Host.read("resource").clear
    RUBY

    %i[nil bool integer float string array hash].each { |type| assert_includes usage[type], 'clear' }
    refute_includes usage[:unknown], 'clear'
    refute_includes usage[:range], 'clear'
  end

  def test_hash_key_types_include_literal_stores_and_rbs_hash_returns
    local = rite('h={"a"=>1}; h[:b]=2')
    assert_equal Set[:string, :symbol], local.hash_key_types

    signatures = <<~RBS
      type host_value = nil | bool | Integer | Float | String | Array[host_value] | Hash[String, host_value]
      module Host
        def self.read: (String) -> host_value
      end
    RBS
    host = rite(<<~RUBY, rbs: signatures)
      module Host
        def self.read(path)
          nil
        end
      end
      Host.read("resource")
    RUBY
    assert_equal Set[:string], host.hash_key_types
  end

  def test_unknown_hash_key_store_stays_conservative
    assert_equal Set[:unknown], rite('h={}; h[Object.new.unknown]=1').hash_key_types
  end

  def test_untyped_rbs_return_keeps_hash_key_types_conservative
    signatures = <<~RBS
      module Host
        def self.write: (String, untyped) -> untyped
      end
    RBS
    typed = rite(<<~RUBY, rbs: signatures)
      module Host; end
      Host.write("resource", 1)
    RUBY
    assert_equal Set[:unknown], typed.hash_key_types
  end

  def test_block_call_preserves_other_local_receiver_types
    typed = rite(<<~RUBY)
      def collect_seen
        seen = {}
        yield 1 if block_given?
        seen[:a] = true
      end
    RUBY

    usage = typed.receiver_method_usage
    assert_includes usage[:hash], '[]='
    refute_includes usage[:unknown], '[]='
    call = typed.typed_calls.find { |row| row[:method] == '[]=' }
    assert_equal [:hash], call[:receiver]
  end

  def test_hash_copying_operations_keep_key_types_conservative
    assert_equal Set[:string, :unknown], rite('source={"a"=>1}; h={**source}').hash_key_types
    assert_equal Set[:unknown], rite('h={}; h.replace(Object.new.unknown)').hash_key_types
    assert_equal Set[:unknown], rite('h={}; h.merge!(Object.new.unknown)').hash_key_types
  end

  def test_typed_calls_include_index_argument_types
    typed = rite('a=[1,2]; a[0]; a[0.0]; a[0..1]')
    calls = typed.typed_calls.select { |call| call[:method] == '[]' }
    assert calls.any? { |call| %w[GETIDX GETIDX0].include?(call[:opcode]) && call[:arguments] == [[:integer]] }
    assert calls.any? { |call| call[:opcode] == 'GETIDX' && call[:arguments] == [[:float]] }
    assert calls.any? { |call| call[:opcode] == 'GETIDX' && call[:arguments] == [[:range]] }
  end

  def test_rbs_return_type_applies_to_generic_singleton_method
    signatures = <<~RBS
      module HostValue
        def self.fetch: () -> String
      end
    RBS
    usage = rite(<<~RUBY, rbs: signatures).receiver_method_usage
      module HostValue
        def self.fetch
          nil
        end
      end
      HostValue.fetch.clear
    RUBY

    assert_includes usage[:string], 'clear'
    refute_includes usage[:unknown], 'clear'
  end

  def test_rbs_parameter_types_seed_focused_method_entries
    signatures = <<~RBS
      class HostReader
        def read: (Integer?) -> String?
      end
      class HostWriter
        def write: (String) -> Integer
      end
    RBS
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: <<~RUBY)
      class HostReader
        def read(length=nil)
          length.nil?
          length.is_a?(Integer)
        end
      end
      class HostWriter
        def write(message)
          message.is_a?(String)
        end
      end
    RUBY
    raise error unless status.success?
    raw = Chiburu::Rite.new(bytes)
    methods = raw.records.each_index.filter_map do |index|
      calls = raw.send(:calls_for, raw.records[index]).map { |call| call[:method] }
      name = if calls.include?('nil?') && calls.include?('is_a?')
        'read'
      elsif calls.include?('is_a?')
        'write'
      end
      [name, index] if name
    end.to_h
    assert_equal %w[read write], methods.keys.sort

    typed = Chiburu::Rite.new(bytes, rbs: signatures, type_context: {
      call_targets: {
        [:'user:HostReader', 'read'] => methods.fetch('read'),
        [:'user:HostWriter', 'write'] => methods.fetch('write')
      }
    })
    usage = typed.receiver_method_usage

    refute_includes usage[:unknown], 'nil?'
    refute_includes usage[:unknown], 'is_a?'
    assert_includes usage[:integer], 'nil?'
    assert_includes usage[:nil], 'nil?'
    assert_includes usage[:string], 'is_a?'
  end

  def test_annotations_expose_typed_send_receiver
    typed = rite(<<~RUBY)
      def guarded(value)
        if value.is_a?(String)
          value.clear
        end
      end
    RUBY

    clear = typed.type_annotations.values.flat_map(&:values).find { |row| row[:method] == 'clear' }
    refute_nil clear
    assert_equal [:string], clear[:receiver]
    assert clear[:registers].values.include?([:string])
  end
  def test_is_a_refines_unknown_method_result_after_guard
    usage = rite(<<~RUBY).receiver_method_usage
      def validate(app, env)
        result = app.call(env)
        raise unless result.is_a?(Array)
        result.size
        result[2]
      end
    RUBY

    assert_includes usage[:array], 'size'
    assert_includes usage[:array], '[]'
    refute_includes usage[:unknown], 'size'
    refute_includes usage[:unknown], '[]'
  end


  def test_array_element_union_types_dynamic_index
    usage = rite(<<~RUBY).receiver_method_usage
      items = ["text", 1]
      index = "x".size - 1
      items[index].to_s
    RUBY

    assert_includes usage[:string], 'to_s'
    assert_includes usage[:integer], 'to_s'
    assert_includes usage[:nil], 'to_s'
    refute_includes usage[:unknown], 'to_s'
  end

  def test_array_push_widens_element_type
    usage = rite(<<~RUBY).receiver_method_usage
      items = []
      items.push("text")
      index = "x".size - 1
      items[index].to_s
    RUBY

    assert_includes usage[:string], 'to_s'
    assert_includes usage[:nil], 'to_s'
    refute_includes usage[:unknown], 'to_s'
  end
  def test_array_literal_tuple_refines_constant_index
    usage = rite(<<~RUBY).receiver_method_usage
      value = [200, {}, []]
      value[2].each { |item| item }
    RUBY

    assert_includes usage[:array], '[]'
    assert_includes usage[:array], 'each'
    refute_includes usage[:unknown], 'each'
  end

end

class TypeVMInterproceduralTest < Minitest::Test
  def compile(source)
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    bytes
  end

  def test_known_call_argument_seeds_target_irep
    bytes = compile(<<~RUBY)
      module Chiburu
        def self.run(app)
          app.clear
        end
      end
      Chiburu.run('text')
    RUBY
    raw = Chiburu::Rite.new(bytes)
    target = raw.records.each_index.find do |index|
      raw.send(:calls_for, raw.records[index]).any? { |call| call[:method] == 'clear' }
    end
    refute_nil target
    owner = :'user_class:Chiburu'
    typed = Chiburu::Rite.new(bytes, type_context: {
      constant_types: {'Chiburu' => owner},
      call_targets: {[owner, 'run'] => target}
    })

    usage = typed.receiver_method_usage
    assert_includes usage[:string], 'clear'
    refute_includes usage[:unknown], 'clear'
  end

  def test_known_call_return_tuple_flows_back_to_caller
    bytes = compile(<<~RUBY)
      module Chiburu
        def self.run(app)
          result = app.call({})
          result[2].each { |item| item }
        end
      end
      class App
        def call(env)
          [200, {}, []]
        end
      end
      Chiburu.run(App.new)
    RUBY
    raw = Chiburu::Rite.new(bytes)
    run_target = raw.records.each_index.find do |index|
      calls = raw.send(:calls_for, raw.records[index]).map { |call| call[:method] }
      calls.include?('call') && calls.include?('each')
    end
    app_target = raw.records.each_index.find do |index|
      names = raw.send(:instructions_for, raw.records[index]).map { |ins| ins[:name] }
      names.count('ARRAY') >= 2 && names.include?('RETURN')
    end
    refute_nil run_target
    refute_nil app_target

    chiburu = :'user_class:Chiburu'
    app_class = :'user_class:App'
    app = :'user:App'
    typed = Chiburu::Rite.new(bytes, type_context: {
      constant_types: {'Chiburu' => chiburu, 'App' => app_class},
      class_instances: {app_class => app},
      call_targets: {[chiburu, 'run'] => run_target, [app, 'call'] => app_target}
    })

    usage = typed.receiver_method_usage
    assert_includes usage[:array], '[]'
    assert_includes usage[:array], 'each'
    refute_includes usage[:unknown], 'each'
  end
end

class TypeVMUpvarTest < Minitest::Test
  def rite(source, rbs: nil)
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    Chiburu::Rite.new(bytes, rbs: rbs)
  end

  def test_block_capture_propagates_upvar_receiver_type
    typed = rite(<<~RUBY)
      out = []
      3.times do |i|
        out.push(i)
      end
    RUBY

    usage = typed.receiver_method_usage
    assert_includes usage[:array], 'push'
    refute_includes usage[:unknown], 'push'

    upvar = typed.type_annotations.values.flat_map(&:values).find { |row| row[:upvar_assumption] && row[:upvar_assumption][:capture_time_type] }
    refute_nil upvar
    assert_equal [:array], upvar[:upvar_assumption][:receiver_types]
    assert_equal true, upvar[:upvar_assumption][:mutation_ignored]
  end

  def test_upvar_write_is_explicitly_annotated_as_ignored
    typed = rite(<<~RUBY)
      value = []
      1.times do
        value = 'changed'
      end
      value.clear
    RUBY

    typed.receiver_method_usage
    write = typed.type_annotations.values.flat_map(&:values).find { |row| row[:upvar_assumption] && row[:upvar_assumption][:write_ignored] }
    refute_nil write
    assert_equal true, write[:upvar_assumption][:mutation_ignored]
  end
end

class TypeVMArraySlotRefinementTest < Minitest::Test
  def rite(source, rbs: nil)
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    Chiburu::Rite.new(bytes, rbs: rbs)
  end

  def test_guarded_rest_array_slot_survives_empty_path_join
    usage = rite(<<~RUBY).receiver_method_usage
      def consume(*buffers)
        unless buffers.empty?
          raise unless buffers[0].is_a?(String)
        end
        unless buffers.empty?
          buffers[0].clear
        end
      end
    RUBY

    assert_includes usage[:string], 'clear'
    assert_includes usage[:nil], 'clear'
    refute_includes usage[:unknown], 'clear'
  end
  def test_addilv_preserves_integer_loop_index_for_getidx
    typed = rite(<<~RUBY)
      values = [1, 2]
      i = 0
      while i < values.length
        values[i]
        i += 1
      end
    RUBY
    calls = typed.typed_calls.select { |call| call[:method] == '[]' }
    assert calls.any?
    calls.each { |call| assert_equal [[:integer]], call[:arguments] }
  end

  def test_sdef_records_receiver_type
    typed = rite('h = {}; def h.answer; 42; end')
    rows = typed.type_annotations.values.flat_map(&:values).select { |row| row[:sdef_receiver] }
    assert_equal [[:hash]], rows.map { |row| row[:sdef_receiver] }
  end

end
