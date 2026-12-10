# frozen_string_literal: true

module ChiburuPrototype
  # Transitional index for opaque legacy fragments. No WAT AST reconstruction.
  # Preserve the old lexical retention rule exactly for generated escaped data.
  class CompletionDataIndex
    attr_reader :manifest
    def prune(wat, addresses)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      raise ArgumentError, 'nonnegative integer addresses required' unless addresses.all? { |at| at.is_a?(Integer) && at >= 0 }
      candidates = addresses.uniq.to_h { |at| [at.to_s, true] }
      counts = Hash.new(0)
      wat.scan(/\(i32.const ([0-9]+)\)/) { |m| counts[m[0]] += 1 if candidates.key?(m[0]) }
      # Generated payloads use hex escapes. A literal '(' could contain another
      # candidate reference; keep the sequential legacy behavior in that case.
      unusual = false
      removed = []
      result = wat.gsub(/\(data \(i32.const ([0-9]+)\) "([^"]*)"\)/) do |form|
          at = Regexp.last_match(1)
          unusual ||= Regexp.last_match(2).include?('(')
          if candidates.key?(at) && counts[at] == 1
            removed << at.to_i
            ''
          else
            form
          end
      end
      if unusual
        removed.clear
        result = wat
        addresses.uniq.each do |at|
          next unless result.scan(/\(i32.const #{at}\)/).length == 1
          result = result.gsub(/\(data \(i32.const #{at}\) "[^"]*"\)/, '')
        end
      end
      @manifest = {'candidate_addresses' => candidates.size, 'removed_addresses' => removed,
                   'legacy_fallback' => unusual, 'input_bytes' => wat.bytesize,
                   'output_bytes' => result.bytesize,
                   'seconds' => Process.clock_gettime(Process::CLOCK_MONOTONIC) - started,
                   'scope' => 'existing completion-data cleanup only; no method deletion'}
      result
    end
  end
end
