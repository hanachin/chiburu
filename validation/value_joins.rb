# frozen_string_literal: true

require 'json'
require 'tmpdir'
require 'open3'

# Rebuild the original 13 method bodies from the clock app's source bytecode.
# Every response and the two writes are checked independently of the compiler.
module ValueJoinChecks
  ROOT = File.expand_path('..', __dir__)
  INPUTS = [nil, ''.b, 'yes'.b, 'no'.b, "\x00\xff".b, '0'.b, 'z'.b * 32].freeze

  STDIO = JSON.parse(File.read(File.join(ROOT, 'src/contracts/host.json'))).fetch('operations')
              .find { |op| op.fetch('id') == 'wit_stdio_write' }.fetch('module')

  def self.response(mode, input)
    yes = input == 'yes'
    outside = 'outside'.dup
    value = case mode
            when 'same-value' then 7
            when 'integer', 'heap-change' then yes ? 7 : 2
            when 'optional', 'ivar' then yes ? 7 : nil
            when 'boolean' then yes
            when 'capture' then yes ? 3 : 2
            when 'argument' then yes ? outside : 'right'.dup
            when 'encoding' then yes ? 'left'.dup : 'right'.b
            when 'string-identity' then (yes ? 'outside'.dup : 'right'.dup).equal?(outside)
            else yes ? 'left'.dup : 'right'.dup
            end
    other = value if mode == 'string-alias'
    value.replace('changed') if mode == 'string-alias'
    value += 2 if mode == 'integer' || (mode == 'optional' && value)
    parts = [value.to_s]
    parts << other if mode == 'string-alias'
    parts << outside if mode == 'argument'
    parts << (yes ? 'A' : 'B') if mode == 'two-strings'
    parts << (yes ? '1' : '0') if mode == 'heap-change'
    parts << value.encoding.name if mode == 'encoding'
    body = parts.map(&:b).join
    ([200, 0, body.bytesize].pack('V*') + body).unpack1('H*')
  end

  # After a host write these values need a proof of identity or of the
  # captured return slot. Also compile a pure variant to check that the
  # original value joins are still available on paths without host effects.
  ORDER_SENSITIVE = %w[string string-alias capture string-identity].freeze

  def self.replace_literal_writes(body)
    body.fetch('instructions').each_with_index do |row, index|
      next unless row['op'] == 'SEND' && body.fetch('symbols').fetch(row['args'][1]) == 'write'

      literal = body['instructions'].fetch(index - 1)
      raise 'Expected literal argument to write' unless literal['op'] == 'STRING' && literal['args'][0] == row['args'][0] + 1
      length = [body.fetch('pool').fetch(literal['args'][1]).fetch('bytes')].pack('H*').bytesize
      raise 'Expected a small literal write' unless (0..7).cover?(length)
      row.merge!('op' => "LOADI_#{length}", 'args' => [row['args'][0]])
    end
  end

  def self.run(ordered: true)
    base = File.join(ROOT, 'validation/fixtures/compiler/clock-twice.json')
    baseline = File.join(ROOT, 'compiler/ruby/build/native-core-baseline.json')
    fixtures = File.readlines(File.join(__dir__, 'fixtures/value-joins.jsonl')).map { |line| JSON.parse(line) }
    fixtures.select! { |fixture| ORDER_SENSITIVE.include?(fixture.fetch('mode')) } unless ordered
    Dir.mktmpdir('value-joins-') do |dir|
      fixtures.each do |fixture|
        mode = fixture.fetch('mode')
        program = JSON.parse(File.read(base))
        snapshot = program.fetch('snapshot')
        fixture.fetch('changes').each do |keys, value|
          parent = keys[0...-1].reduce(snapshot) { |obj, key| obj.fetch(key) }
          parent[keys.last] = value
        end
        unless ordered
          body = snapshot.fetch('ireps').find { |record| record.fetch('id') == 41 }
          replace_literal_writes(body)
        end
        prepared = File.join(dir, 'prepared.json')
        File.write(prepared, JSON.generate(program))
        output, status = Open3.capture2e(ENV.fetch('CHIBURU_ANALYSIS'), prepared, baseline, dir)
        raise "#{mode}: #{output}" unless status.success?
        manifest = JSON.parse(File.read(File.join(dir, 'manifest.json')))
        counts = manifest.fetch('continuation_boundary_diagnostics').fetch('counts')
        value_count = %w[joined_values joined_values_after_writes joined_caller_values joined_continuation_values].sum { |kind| counts.fetch("Joined:#{kind}", 0) }
        exact_count = %w[joined_effects joined_caller_state joined_continuation_state].sum { |kind| counts.fetch("Joined:#{kind}", 0) }
        # Replacing the writes leaves a scalar diamond in the capture fixture.
        # Its two integer results can already merge in the local forward region.
        value_count += manifest.fetch('merged_forward_regions') if mode == 'capture' && !ordered
        expected_values = ordered && ORDER_SENSITIVE.include?(mode) ? 0 : fixture.fetch('value_joins')
        raise "#{mode}: expected #{expected_values} value joins, got #{value_count}" unless value_count == expected_values
        raise "#{mode}: expected #{fixture.fetch('exact_joins')} exact joins, got #{exact_count}" unless exact_count == fixture.fetch('exact_joins')
        writes = INPUTS.map { |input| ordered ? [input == 'yes' ? 'yes' : 'no', 'tail'] : [] }
        requests = INPUTS.each_with_index.map do |input, index|
          fields = input ? [1, 1].pack('V*') + 'X' + [input.bytesize].pack('V') + input : [0].pack('V')
          {id: index.to_s, raw_hex: (fields + [0].pack('V')).unpack1('H*'),
           host: writes[index].map { |msg| {hex: [msg.bytesize].pack('V').unpack1('H*')} }}
        end
        path = File.join(dir, 'requests.json')
        File.write(path, JSON.generate(requests))
        output, status = Open3.capture2e(ENV.fetch('NODE', 'node'), File.join(__dir__, 'execute_host.mjs'),
                                         File.join(dir, 'application.wasm'), path)
        raise "#{mode}: #{output}" unless status.success?
        observed = JSON.parse(output)
        raise "#{mode}: incomplete result" unless observed.size == INPUTS.size
        observed.each_with_index do |row, index|
          calls = writes[index].map do |msg|
            {'module' => STDIO, 'name' => 'write', 'hex' => ([msg.bytesize].pack('V') + msg).unpack1('H*')}
          end
          expected = {'id' => index.to_s, 'status' => 0, 'hex' => response(mode, INPUTS[index]), 'calls' => calls}
          repeat = row.values_at('first_call_count', 'second_call_count', 'second_status', 'second_length')
          unless row.slice(*expected.keys) == expected && repeat == [calls.size, calls.size, 1, 0]
            raise "#{mode} input #{index}: #{row.inspect}"
          end
          yield row, expected if block_given?
        end
      end
    end
    puts "#{fixtures.size} value join programs, #{fixtures.size * INPUTS.size} responses, #{ordered ? 'with ordered host writes' : 'without host writes'}, matched CRuby"
  end
end
