# frozen_string_literal: true
require_relative 'rite'
require 'json'
require 'open3'
module Chiburu
  # Conservative literal-shaped RITE extraction. No source evaluation.
  class StaticRegexp
    def self.extract(bytes, dynamic: false)
      rite = Rite.new(bytes)
      entries = []
      rite.records.each do |record|
        table = rite.send(:tables, record)
        ins = rite.send(:instructions_for, record)
        raise ArgumentError, 'extended Regexp operands are unsupported' if ins.any? { |i| i[:name].start_with?('EXT') } && table[:symbols].include?('Regexp')
        ins.each_with_index do |item, index|
          next unless %w[GETCONST GETMCNST].include?(item[:name]) && table[:symbols][bytes.getbyte(item[:pc] + 2)] == 'Regexp'
          # Reading the current match does not construct a pattern.
          following = ins[index + 1]
          if following && %w[SEND SEND0].include?(following[:name]) && table[:symbols][bytes.getbyte(following[:pc] + 2)] == 'last_match'
            next
          end
          # last_match(index) first loads an argument into the following register.
          following = ins[index + 2]
          if following && %w[SEND SEND0].include?(following[:name]) && table[:symbols][bytes.getbyte(following[:pc] + 2)] == 'last_match'
            next
          end
          count = ins[index + 2]&.fetch(:name) == 'STRING' ? 2 : 1
          sequence = ins[[index - 1, 0].max, 3 + count]
          unless sequence.map { |i| i[:name] } == %w[OCLASS GETMCNST] + ['STRING'] * count + ['SEND']
            next if dynamic
            raise ArgumentError, 'only static Regexp literals are supported'
          end
          prior = sequence[0...-1]
          pc = sequence.last[:pc]
          unless table[:symbols][bytes.getbyte(pc + 2)] == 'compile' && bytes.getbyte(pc + 3) == count
            next if dynamic
            raise ArgumentError, 'only static Regexp.compile is supported'
          end
          receiver = bytes.getbyte(pc + 1)
          registers = prior.map { |i| bytes.getbyte(i[:pc] + 1) }
          unless registers == [receiver, receiver] + (1..count).map { |n| receiver + n }
            raise ArgumentError, 'unresolved Regexp operands'
          end
          source, flags = prior.last(count).map { |i| table[:pool].fetch(bytes.getbyte(i[:pc] + 2)).dup.force_encoding(Encoding::UTF_8) }
          flags ||= ''
          raise ArgumentError, 'Regexp must be UTF-8' unless source.valid_encoding? && flags.valid_encoding?
          entries << {source: source, flags: flags}
        end
      end
      entries.uniq
    end

    def self.required?(bytes)
      Rite.new(bytes).symbols.include?('Regexp')
    end

    def self.runtime_compiler?(bytes)
      rite = Rite.new(bytes)
      rite.records.any? do |record|
        pool = rite.send(:tables, record)[:pool]
        instructions = rite.send(:instructions_for, record)
        # Captured, unused String handles may still contain this text. Only
        # executable loads require the converter; extended operands are kept
        # conservatively until their pool indices can be proven here.
        pool.include?('regexp://pattern') && (
          instructions.any? { |ins| ins[:name].start_with?('EXT') } ||
          instructions.any? { |ins| ins[:name] == 'STRING' && pool[bytes.getbyte(ins[:pc] + 2)] == 'regexp://pattern' }
        )
      end
    end

    def self.dynamic?(bytes)
      extract(bytes)
      false
    rescue ArgumentError
      true
    end

    def self.ruby_source(entries, runtime: File.expand_path('../../runtime/regexp.rb', __dir__), required: false, dynamic: false)
      return '' if entries.empty? && !required
      cases = entries.each_with_index.map do |entry, index|
        source = entry.fetch('source').dump
        raw_flags = entry.fetch('flags')
        flags = raw_flags.dump
        options = (raw_flags.include?('i') ? 1 : 0) | (raw_flags.include?('x') ? 2 : 0) | (raw_flags.include?('m') ? 4 : 0)
        args = dynamic ? "source, #{options}, #{index}" : "#{index}, source, #{options}"
        "    return Regexp.new(#{args}) if source == #{source} && flags == #{flags}\n"
      end.join
      extra = dynamic ? File.read(File.join(File.dirname(runtime), 'regexp-dynamic.rb')) : ''
      fallback = dynamic ? "options = 0\n    options += 1 if flags.include?('i')\n    options += 2 if flags.include?('x')\n    options += 4 if flags.include?('m')\n    Regexp.new(source, options)" : "raise ArgumentError, 'Regexp pattern was not registered at build time'"
      File.read(runtime) + extra + "\nclass Regexp\n  def self.compile(source, flags = '')\n#{cases}    #{fallback}\n  end\nend\n"
    end

    def self.worker_source(entries, dynamic: false)
      return "import {dynamicRegexpHost} from '../regexp-dynamic-host.mjs';\nexport default dynamicRegexpHost(#{JSON.generate(entries)});\n" if dynamic
      return "export default undefined;\n" if entries.empty?
      "import {regexpHost} from '../regexp-host.mjs';\nexport default regexpHost(#{JSON.generate(entries)});\n"
    end

    def self.compile(bytes, dynamic: false)
      entries = extract(bytes, dynamic: dynamic)
      return [] if entries.empty?
      script = File.expand_path('../../tools/regexp-compile-cli.cjs', __dir__)
      output, error, status = Open3.capture3('node', script, stdin_data: JSON.generate(entries))
      raise ArgumentError, error.strip unless status.success?
      JSON.parse(output)
    end
  end
end
