# frozen_string_literal: true
require 'timeout'
require 'tempfile'
require_relative 'focus_build'

module Chiburu
  # Reuse the field schema, relocation, reachability and type DCE. Only the
  # capture transport and final compilation differ from the Wasm target.
  class NativeFocusBuild < FocusBuild
    def run(source:, bytecode:, work:, compiler:)
      settings = self.class.settings
      ordinary = {status: 'ordinary', mode: settings[:mode], rite_path: bytecode,
        runtime_path: File.join(@root, 'runtime/src/lib.rs')}
      return ordinary.merge(reason: 'disabled') if settings[:mode] == 'off'
      if FocusEntry.analyze(source)[:kind] == 'none'
        raise Unsupported, 'Chiburu.focus is absent' if settings[:mode] == 'required'
        return ordinary.merge(reason: 'no focus boundary')
      end
      FileUtils.mkdir_p(work)
      capture(@root, work, bytecode, native_compiler: compiler)
      specialize(@root, work, bytecode, compile_wasm: false).merge(status: 'specialized', mode: settings[:mode])
    rescue Unsupported => error
      raise if settings[:mode] == 'required'
      warn "Chiburu.focus: using ordinary CLI build: #{error.message}"
      ordinary.merge(status: 'fallback', reason: error.message)
    end

    def run_native_capture(executable, bytecode, output)
      Tempfile.create('chiburu-native-capture') do |stdout|
        Tempfile.create('chiburu-native-capture-error') do |stderr|
          pid = Process.spawn(executable, bytecode, in: File::NULL, out: stdout, err: stderr)
          begin
            _, status = Timeout.timeout(self.class.settings[:capture_timeout_ms] / 1000.0) { Process.wait2(pid) }
          rescue Timeout::Error
            Process.kill('KILL', pid) rescue Errno::ESRCH
            Process.wait(pid) rescue Errno::ECHILD
            raise Unsupported, 'initialization exceeded capture time limit'
          end
          stderr.rewind
          diagnostic = stderr.read.strip
          raise Unsupported, diagnostic.empty? ? 'initialization trapped' : diagnostic unless status.success?
          stdout.rewind
          fields = stdout.each_line.map do |line|
            values = line.split.map { |v| Integer(v, 10) }
            raise 'invalid native focus field' unless values.length == 4
            values
          end
          Chiburu.write(output, JSON.pretty_generate(format: 1, fields: fields) + "\n")
        end
      end
    end
  end
end
