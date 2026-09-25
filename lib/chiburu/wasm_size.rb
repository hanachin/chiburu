# frozen_string_literal: true
require 'json'
require 'open3'
require_relative 'tasks'

module Chiburu
  class WasmSize
    HOST_JS = %w[worker.mjs worker-runtime.mjs services.mjs time-host.mjs rack.mjs].freeze
    CASES = {
      'literal' => {source: '42', budget: 6 * 1024, details: false, forbidden: %w[op_enumerable]},
      'string_size' => {source: '"abc".size', budget: 32 * 1024, details: true, forbidden: %w[op_symbol_class op_symbol_all_symbols chiburu_core_279 chiburu_core_280 chiburu_core_281 chiburu_core_282 chiburu_core_283 op_string_ext op_enumerable op_range op_float]},
      'array' => {source: '[1,2]', budget: 36 * 1024, details: true, forbidden: %w[op_send]},
      'hash' => {source: '{a: 1}', budget: 52 * 1024, details: true, forbidden: %w[op_send]},
      'template' => {application: 'tests/rack-app.rb', budget: 240 * 1024, details: true, forbidden: %w[chiburu_core_223 chiburu_core_224 chiburu_core_225 chiburu_core_226 chiburu_core_227 op_kernel_parse_integer op_kernel_parse_float op_kernel_fail op_kernel_method_name op_kernel_callee_name op_string_tr op_string_tr_bang op_string_tr_s op_string_tr_s_bang op_string_dump op_string_swapcase] + Features::STRING_SCAN_NATIVE_FEATURES}
    }.freeze

    def initialize(root)
      @root = File.expand_path(root)
    end

    def run
      defaults = VMConfig::LIMITS.transform_values { |_variable, default, _maximum| default }
      raise 'WASM size budgets require default VM capacities' unless VMConfig.settings == defaults
      raise 'WASM size budgets require CHIBURU_RANGE_EXT=1' unless ENV.fetch('CHIBURU_RANGE_EXT','1') == '1'
      out = File.join(@root,'.build/wasm-size')
      FileUtils.mkdir_p(out)
      rows = CASES.map do |name, config|
        host = name == 'template'
        application = config.fetch(:application, 'app/template.rb')
        source = config[:source] || RackEntry.combine(File.binread(File.join(@root,'runtime/rack.rb')), File.binread(File.join(@root,application)))
        rb = File.join(out,"#{name}.rb"); mrb = File.join(out,"#{name}.mrb"); wasm = File.join(out,"#{name}.wasm")
        File.write(rb, source)
        checked(ENV.fetch('MRBC','mrbc'), '-o', mrb, rb)
        flags = Features.new(File.binread(mrb), real_host: host).configuration(File.join(@root,'runtime'),host_bridge:host,real_host:host,error_details:config[:details])
        command = [ENV.fetch('RUSTC','rustc'), *Tasks.rust_flags]
        command += ['--extern', "libm=#{File.join(@root,'.build/libm.rlib')}"] if flags.any? { |flag| %w[op_integer_pow op_numeric_ceil op_numeric_floor op_numeric_round op_numeric_truncate op_numeric_divmod op_numeric_mod op_numeric_div op_numeric_ceildiv op_numeric_pow].include?(flag) }
        Tasks.with_irep_capacity(mrb, flags) do |irep_flags|
          checked(*command,*irep_flags,*flags.flat_map { |flag| ['--cfg',flag] },File.join(@root,'runtime/src/lib.rs'),'-o',wasm)
        end
        unwanted = flags & config[:forbidden]
        size = File.size(wasm)
        bytecode_size = File.size(mrb)
        row = {case:name,wasm_bytes:size,bytecode_bytes:bytecode_size,budget_bytes:config[:budget],flags:flags,unexpected_flags:unwanted,passed:size<=config[:budget] && unwanted.empty?}
        if host
          host_js_bytes = HOST_JS.sum { |file| File.size(File.join(@root,file)) }
          row.merge!(host_js_bytes:host_js_bytes,bundle_bytes:size+bytecode_size+host_js_bytes,host_js_files:HOST_JS)
        end
        row
      end
      version, error, status = Open3.capture3(ENV.fetch('RUSTC','rustc'),'--version')
      raise error unless status.success?
      report = {rustc:version.strip,vm_config:VMConfig.settings,cases:rows}
      Chiburu.write(File.join(@root,'results/wasm-size.json'),JSON.pretty_generate(report)+"\n")
      puts JSON.generate(rows.map { |row| row.reject { |key,_| key==:flags } })
      raise 'WASM size regression: see results/wasm-size.json' unless rows.all? { |row| row[:passed] }
    end

    private

    def checked(*command)
      _, error, status = Open3.capture3(*command)
      raise "#{File.basename(command.first)} failed: #{error}" unless status.success?
    end
  end
end
