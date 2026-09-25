# frozen_string_literal: true
require_relative 'tasks'
module Chiburu
  class FloatTextCheck
    def initialize(root) = @root = root
    def run
      dir = File.join(@root, '.build/float-text-check')
      FileUtils.mkdir_p(dir)
      reference = ENV.fetch('MRUBY', 'mruby')
      version, status = Open3.capture2e(reference, '--version')
      raise 'MRUBY must be standard mruby 4.0.0' unless status.success? && version.include?('mruby 4.0.0 ')
      rng = Random.new(193)
      values = [0.1, 0.3333333333333333, 5e-324, 2.2250738585072014e-308,
                1.7976931348623157e308, 9.999999999999999e14, 9.999999999999999e-5]
      100.times do
        value = [rng.rand(1 << 64)].pack('Q<').unpack1('E')
        values << value if value.finite?
      end
      rows = values.each_with_index.map do |value, index|
        expected, status = Open3.capture2e(reference, '-e', "puts (#{value}).to_s")
        raise expected unless status.success?
        source = "value = #{value}\nexpected = #{expected.strip.dump}\nraise value.to_s unless value.to_s == expected\nputs 'CHIBURU_PROBE_PASS'\n"
        ruby = File.join(dir, "#{index}.rb")
        bytecode = File.join(dir, "#{index}.mrb")
        Chiburu.write(ruby, source, if_changed: true)
        unless File.file?(bytecode) && File.mtime(bytecode) >= File.mtime(ruby) && File.mtime(bytecode) >= File.mtime(ENV.fetch('MRBC'))
          raise 'compile failed' unless system(ENV.fetch('MRBC'), '-o', bytecode, ruby)
        end
        output, status = Open3.capture2e(reference, '-b', bytecode)
        raise "reference RITE failed: #{output}" unless status.success? && output.lines.any? { |line| line.strip == 'CHIBURU_PROBE_PASS' }
        {file: value.to_s, expected: expected.strip, bytecode: bytecode}
      end
      manifest = File.join(dir, 'results.json')
      File.write(manifest, JSON.generate(rows))
      raise 'execution failed' unless system(ENV.fetch('NODE', 'node'), File.join(@root, 'lib/chiburu/probe-runner.mjs'), File.join(@root, '.build/vm/float-text.wasm'), manifest)
      measured = JSON.parse(File.read(manifest))
      failures = measured.reject { |row| row['status'] == 'passed' }
      report = {seed: 193, scope: 'Decimal literals compiled by mrbc; not raw IEEE-754 bit injection', vm_config: VMConfig.settings,
                reference: version.strip, cases: measured.map { |row| row.reject { |key, _| key == 'bytecode' } }, count: measured.size, failed: failures.size}
      Chiburu.write(File.join(@root, 'results/float-text.json'), JSON.pretty_generate(report) + "\n")
      raise "Float text mismatches: #{failures}" unless failures.empty?
      puts JSON.generate(float_text_cases: measured.size, all_pass: true)
    end
  end
end
