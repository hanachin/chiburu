# frozen_string_literal: true

require 'digest'
require 'json'
require 'open3'
require_relative 'value_joins'

module TlcTrace
  module_function

  def generate(kind, root, working)
    name = {'application' => 'NativeWasmData', 'effects' => 'NativeEffectsData'}.fetch(kind)
    trace = File.join(working, 'trace.json')
    diagnostic = File.join(root, 'validation/check_diagnostics.mjs')
    output, status = Open3.capture2e(ENV.fetch('NODE', 'node'), diagnostic, ENV.fetch('CHIBURU_ANALYSIS'), kind, trace)
    raise output unless status.success?
    observations = JSON.parse(File.read(trace)).map do |record|
      actual, expected = record.values_at('actual', 'expected')
      if kind == 'application'
        {
          nativeStatus: actual.fetch('status'), referenceStatus: expected.fetch('status'),
          nativeBytes: actual.fetch('hex'), referenceBytes: expected.fetch('hex'),
          secondStatus: actual.fetch('second_status'), secondLength: actual.fetch('second_length'),
          imports: record.fetch('imports')
        }
      else
        effect(actual, expected)
      end
    end
    if kind == 'effects'
      ValueJoinChecks.run { |actual, expected| observations << effect(actual, expected) }
    end
    records = observations.map do |observation|
      fields = observation.map { |field, value| "#{field} |-> #{JSON.generate(value, ascii_only: true)}" }
      "[#{fields.join(', ')}]"
    end
    data = "---------------- MODULE #{name} ----------------\n"
    data += "Observations == <<#{records.join(",\n")}>>\n======================================================\n"
    File.write(File.join(working, "#{name}.tla"), data)
    { observations: records.length, data_sha256: Digest::SHA256.hexdigest(data) }
  end

  def effect(actual, expected)
    {
      nativeResult: json_literal(actual.values_at('status', 'hex')),
      referenceResult: json_literal(expected.values_at('status', 'hex')),
      nativeCalls: json_literal(actual.fetch('calls')), referenceCalls: json_literal(expected.fetch('calls')),
      firstCalls: actual.fetch('first_call_count'), secondCalls: actual.fetch('second_call_count'),
      secondStatus: actual.fetch('second_status'), secondLength: actual.fetch('second_length')
    }
  end

  # Keep the serialization used by the recorded trace, including key order
  # and separators. The resulting JSON is itself a string in the TLA model.
  def json_literal(value)
    case value
    when Array then "[#{value.map { |item| json_literal(item) }.join(', ')}]"
    when Hash
      entries = value.keys.sort.map { |key| "#{json_literal(key)}: #{json_literal(value.fetch(key))}" }
      "{#{entries.join(', ')}}"
    else JSON.generate(value, ascii_only: true)
    end
  end
end
