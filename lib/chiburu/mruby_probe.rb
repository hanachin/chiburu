# frozen_string_literal: true
require 'prism'
require 'json'
require 'digest'
require 'open3'
require 'timeout'
require_relative 'features'

module Chiburu
  # Isolated upstream assertion probes, not a replacement for mrbtest.
  class MrubyProbe
    HELPERS = %w[assert_equal assert_not_equal assert_true assert_false assert_nil assert_not_nil assert_same assert_not_same].freeze
    HARNESS = <<~'CODE'
      $probe_count = 0
      def probe_check(value)
        $probe_count += 1
        raise RuntimeError, "assertion failed" unless value
      end
      def assert_equal(expected, actual, message = nil); probe_check(expected == actual); end
      def assert_not_equal(expected, actual); probe_check(expected != actual); end
      def assert_true(value, message = nil, diff = nil); probe_check(value == true); end
      def assert_false(value); probe_check(value == false); end
      def assert_nil(value); probe_check(value.nil?); end
      def assert_not_nil(value); probe_check(!value.nil?); end
      def assert_same(expected, actual); probe_check(expected.equal?(actual)); end
      def assert_not_same(expected, actual); probe_check(!expected.equal?(actual)); end
    CODE

    STRING_HELPERS = %w[assert_raise assert_nothing_raised assert_operator].freeze
    STRING_HARNESS = <<~'CODE'
      def assert_raise(klass)
        caught = false
        begin
          yield
        rescue Exception => error
          caught = true
          probe_check(error.class == klass)
        end
        probe_check(caught)
      end
      def assert_nothing_raised
        yield
        probe_check(true)
      end
      def assert_operator(value, operator, other)
        probe_check(value.__send__(operator, other))
      end
    CODE

    HASH_HELPERS = (STRING_HELPERS + %w[assert_predicate assert_not_predicate assert_not_operator assert_iterator assert_nothing_crashed]).freeze
    HASH_HARNESS = <<~'CODE'
      def assert(*labels)
        yield
      end
      def pass
        probe_check(true)
      end
      def assert_raise(klass=StandardError)
        caught=false
        begin
          yield
        rescue klass
          caught=true
        end
        probe_check(caught)
      end
      def assert_nothing_raised
        yield
        probe_check(true)
      end
      def assert_operator(value, operator, other)
        probe_check(value.__send__(operator, other))
      end
      def assert_not_operator(value, operator, other)
        probe_check(!value.__send__(operator, other))
      end
      def assert_predicate(value, predicate)
        probe_check(value.__send__(predicate))
      end
      def assert_not_predicate(value, predicate)
        probe_check(!value.__send__(predicate))
      end
    CODE

    OBJECT_FILES = %w[vformat.rb syntax.rb bs_block.rb iterations.rb methods.rb codegen.rb object.rb module.rb class.rb proc.rb range.rb comparable.rb exception.rb nameerror.rb nomethoderror.rb argumenterror.rb superclass.rb].freeze
    OBJECT_HARNESS = HASH_HARNESS.sub('def assert_raise(klass=StandardError)', 'def assert_raise(klass=StandardError, *labels)').sub('def assert_nothing_raised', 'def assert_nothing_raised(*labels)') + <<~'CODE'
      def assert_raise(*classes)
        classes.pop if classes.last.kind_of?(String)
        classes = [StandardError] if classes.empty?
        caught = nil
        begin
          yield
        rescue Exception => error
          matched = false
          classes.each { |klass| matched = true if error.kind_of?(klass) }
          probe_check(matched)
          caught = error
        end
        probe_check(!caught.nil?)
        caught
      end
      def assert_equal(expected, actual = nil, *labels)
        actual = yield if block_given?
        probe_check(expected == actual)
      end
      def probe_glob_token(pattern, p, char)
        token = pattern[p]
        return p + 1 if token == '?' || (token != '[' && token != '*' && token.ord != 92 && token == char)
        return p + 2 if token.ord == 92 && pattern[p + 1] == char
        if token == '['
          q = p + 1
          invert = pattern[q] == '!' || pattern[q] == '^'
          q += 1 if invert
          matched = false
          while q < pattern.length && pattern[q] != ']'
            first = pattern[q]
            if q + 2 < pattern.length && pattern[q + 1] == '-' && pattern[q + 2] != ']'
              matched = true if char >= first && char <= pattern[q + 2]
              q += 3
            else
              matched = true if char == first
              q += 1
            end
          end
          return q + 1 if q < pattern.length && (invert ? !matched : matched)
        end
        -1
      end
      def probe_glob(pattern, value)
        p = 0; v = 0; star = -1; retry_at = 0
        while v < value.length
          next_p = p < pattern.length ? probe_glob_token(pattern, p, value[v]) : -1
          if next_p >= 0
            p = next_p; v += 1
          elsif p < pattern.length && pattern[p] == '*'
            star = p; p += 1; retry_at = v
          elsif star >= 0
            p = star + 1; retry_at += 1; v = retry_at
          else
            return false
          end
        end
        p += 1 while p < pattern.length && pattern[p] == '*'
        p == pattern.length
      end
      def assert_match(pattern, value, *labels); probe_check(probe_glob(pattern, value)); end
      def assert_raise_with_message_pattern(klass, pattern, *labels)
        caught = false
        begin
          yield
        rescue klass => error
          caught = true
          assert_match(pattern, error.message)
        end
        probe_check(caught)
      end
      def assert_kind_of(klass, value, *labels); probe_check(value.kind_of?(klass)); end
      def assert_include(values, value, *labels); probe_check(values.include?(value)); end
      def assert_not_include(values, value, *labels); probe_check(!values.include?(value)); end
    CODE

    KERNEL_HARNESS = OBJECT_HARNESS + <<~'CODE'
      def assert_raise_with_message(klass, message, *labels)
        error = assert_raise(klass) { yield }
        assert_equal(message, error.message)
      end
    CODE

    NUMERIC_FILES = %w[numeric.rb integer.rb float.rb].freeze
    NUMERIC_HARNESS = KERNEL_HARNESS + <<~'CODE'
      def assert_true(value, *labels); probe_check(value == true); end
      def assert_same(expected, actual, *labels); probe_check(expected.equal?(actual)); end
      def assertion_diff(expected, actual); "values differ"; end
      def assert_float(expected, actual, *labels)
        e = expected.to_f; a = actual.to_f
        if e.finite? && a.finite?
          probe_check((e - a).abs <= 1e-10)
        elsif e.nan? || a.nan?
          probe_check(e.nan? && a.nan?)
        else
          probe_check(e == a)
        end
      end
    CODE

    def initialize(root, cases: nil, gem: nil)
      @gem = gem
      raise ArgumentError, "Invalid mruby gem name" if gem && !gem.match?(/\Amruby-[a-z0-9-]+\z/)
      @selection = cases
      @root = root
      @source = ENV.fetch('MRUBY_SOURCE') { raise 'MRUBY_SOURCE is required (nix develop sets it)' }
      @test_dir = File.join(@source, gem ? "mrbgems/#{gem}/test" : 'test/t')
      raise ArgumentError, "Missing mruby test directory: #{@test_dir}" unless Dir.exist?(@test_dir)
      @out = File.join(root, gem ? ".build/#{gem}-probes" : cases ? '.build/mruby-focused' : '.build/mruby-probes')
      FileUtils.mkdir_p(@out)
    end

    def walk(node, &block)
      yield node
      node.compact_child_nodes.each { |child| walk(child, &block) }
    end

    def inventory
      rows=[]
      Dir[File.join(@test_dir, '*.rb')].sort.each do |file|
        parsed=Prism.parse_file(file)
        parse_errors=parsed.errors.map(&:message)
        setup=[]
        top=parsed.value.statements.body
        # mruby-only syntax may make Prism recover the final assertion. Keep the
        # clean prefix, and pass the final original source tail directly to mrbc.
        # Do not use recovered body boundaries or rewrite the unsupported syntax.
        syntax_tail = nil
        if File.basename(file) == 'syntax.rb' && !parsed.errors.empty? && !top.empty?
          last = top.last
          prefix = File.binread(file).byteslice(0, last.location.start_offset)
          if top.all? { |n| n.is_a?(Prism::CallNode) && n.name == :assert } &&
              parsed.errors.all? { |e| e.location.start_offset >= last.location.start_offset } &&
              Prism.parse(prefix).errors.empty?
            syntax_tail = File.binread(file).byteslice(last.location.start_offset..)
          end
        end
        helper_asserts = []
        numeric_guarded = []
        if @gem || (NUMERIC_FILES + ['argumenterror.rb']).include?(File.basename(file))
          top.each do |node|
            walk(node) { |n| helper_asserts << n if n.is_a?(Prism::CallNode) && n.name == :assert } if node.is_a?(Prism::DefNode)
          end
          top = top.flat_map do |node|
            if node.is_a?(Prism::IfNode) && node.predicate.location.slice == 'Object.const_defined?(:Float)' && node.subsequent.nil?
              numeric_guarded.concat(node.statements.body)
              node.statements.body
            else
              node
            end
          end
        end
        utf8_guards = []
        if %w[string.rb symbol.rb].include?(File.basename(file))
          top.each do |node|
            next unless node.is_a?(Prism::IfNode) && ['UTF8STRING', 'Object.const_defined?(:Float)', 'Symbol.respond_to?(:all_symbols)'].include?(node.predicate.location.slice) && node.subsequent.nil?
            body = node.statements&.body
            next unless body && body.all? { |child| child.is_a?(Prism::CallNode) && child.name == :assert }
            body.each { |child| utf8_guards << [child, node.predicate.location.slice] }
          end
        end
        parameterized = []
        if %w[hash.rb superclass.rb symbol.rb].include?(File.basename(file))
          top.each do |outer|
            next unless outer.is_a?(Prism::CallNode) && outer.name == :each && outer.receiver.is_a?(Prism::ArrayNode)
            assertions=[]
            walk(outer) { |n| assertions << n if n.is_a?(Prism::CallNode) && n.name == :assert }
            parameterized << [assertions.first, outer] if assertions.size == 1
          end
        end
        walk(parsed.value) do |node|
          next unless node.is_a?(Prism::CallNode) && node.name == :assert
          next if helper_asserts.include?(node)
          rows << {file: File.basename(file), line: node.location.start_line, source_sha256: Digest::SHA256.file(file).hexdigest, source_path: file.delete_prefix(@source + '/'), status: parse_errors.empty? ? 'not_run' : 'parse_error', parse_errors: parse_errors, top_level: top.include?(node), guard: numeric_guarded.include?(node) ? 'Object.const_defined?(:Float)' : utf8_guards.find { |pair| pair.first == node }&.last, context: parameterized.any? { |pair| pair.first == node } ? "literal_each" : nil, wrapper: @gem == "mruby-catch" ? node.location.slice : parameterized.find { |pair| pair.first == node }&.last&.location&.slice, code: node.block&.body&.location&.slice}
        end
        if File.basename(file) == 'syntax.rb'
          top.each do |node|
            row = rows.find { |r| r[:file] == 'syntax.rb' && r[:line] == node.location.start_line }
            next unless row && row[:top_level]
            raw = node.equal?(top.last) && syntax_tail ? syntax_tail : node.location.slice
            next unless (syntax_tail || parse_errors.empty?) &&
              (node.equal?(top.last) && syntax_tail || Prism.parse(raw).errors.empty?)
            row[:wrapper] = raw
            row[:code] = raw
            row[:status] = 'not_run'
            row[:extraction] = 'original assertion with source filename and line numbers; mrbc validates syntax'
          end
        end
        setup_nodes = top.flat_map do |node|
          children = node.is_a?(Prism::IfNode) ? node.statements&.body : nil
          children && children.all? { |child| utf8_guards.any? { |pair| pair.first == child } } ? children : [node]
        end
        setup_nodes.each do |node|
          row=rows.find { |item| item[:file]==File.basename(file) && item[:line]==node.location.start_line && (item[:top_level] || item[:guard]) }
          row ||= rows.find { |item| item[:file] == File.basename(file) && item[:wrapper] == node.location.slice }
          if row
            row[:setup]=setup.join("\n")
            helpers=[]
            walk(node) { |n| helpers << n.name.to_s if n.is_a?(Prism::CallNode) && n.name.to_s.start_with?('assert_') }
            allowed = OBJECT_FILES.include?(row[:file]) ? (HASH_HELPERS + %w[assert_kind_of assert_not_include assert_include assert_match assert_raise_with_message_pattern assert_wrong_const_name assert_uninitialized_const]) : row[:file] == "hash.rb" ? HASH_HELPERS : (%w[string.rb array.rb].include?(row[:file]) ? STRING_HELPERS : [])
            allowed = HASH_HELPERS + %w[assert_kind_of assert_not_include assert_include assert_match assert_raise_with_message_pattern assert_raise_with_message] if row[:file] == 'kernel.rb'
            allowed = HASH_HELPERS + %w[assert_float assert_step] if NUMERIC_FILES.include?(row[:file])
            allowed = HASH_HELPERS + %w[assert_argnum_error assert_raise_with_message] if row[:file] == 'argumenterror.rb'
            if @gem
              allowed = HASH_HELPERS + %w[assert_float assert_kind_of assert_not_include assert_include assert_match assert_raise_with_message_pattern assert_wrong_const_name assert_uninitialized_const] + top.grep(Prism::DefNode).map { |d| d.name.to_s }
            end
            allowed += %w[assert_raise_with_message] if @gem == 'mruby-regexp'
            row[:unsupported_helpers]=helpers.uniq-HELPERS-allowed
          else
            nested=false
            walk(node) { |n| nested=true if n.is_a?(Prism::CallNode) && n.name==:assert }
            setup << node.location.slice if !nested || ((@gem || (NUMERIC_FILES + ['argumenterror.rb']).include?(File.basename(file))) && node.is_a?(Prism::DefNode))
          end
        end
      end
      rows
    end

    def command(*args)
      Open3.popen3(*args) do |input,output,error,child|
        input.close
        readers=[Thread.new { output.read }, Thread.new { error.read }]
        begin
          status=Timeout.timeout(3) { child.value }
          [status.success?, readers.map(&:value).join]
        rescue Timeout::Error
          Process.kill('KILL',child.pid) rescue nil
          child.value
          [false, 'timeout']
        ensure
          readers.each(&:join)
        end
      end
    end

    def run
      rows=inventory
      if @selection
        requested=@selection.split(',').map { |value| file,line=value.split(':',2); [file,line && Integer(line)] }
        raise 'Requested mruby case not found' unless requested.all? { |file,line| rows.any? { |row| row[:file]==file && (line.nil? || row[:line]==line) } }
        rows=rows.select { |row| requested.any? { |file,line| row[:file]==file && (line.nil? || row[:line]==line) } }
      end
      if @gem == 'mruby-regexp'
        # The selected UTF-8/Unicode reference build excludes the ASCII-only
        # files in upstream mrbgem.rake. Preserve the shared upstream guard.
        rows.reject! { |row| %w[ascii_case.rb ascii_ctype.rb].include?(row[:file]) }
        shared = File.read(File.join(@test_dir, 'backtracking_stack.rb'))
        rows.each { |row| row[:setup] = shared + "\n" + row[:setup] }
      end
      flags=Set.new(["op_probe_stats"])
      selected=[]
      reference=ENV.fetch('MRUBY', 'mruby')
      version_ok,version=command(reference,'--version')
      raise 'MRUBY must be a standard mruby 4.0.0 executable' unless version_ok && version.include?('mruby 4.0.0 ')
      encoding_ok,encoding=command(reference,'-e','puts __ENCODING__')
      raise 'MRUBY must use MRB_UTF8_STRING to match Chiburu (nix develop supplies it)' unless encoding_ok && encoding.strip=='UTF-8'
      range_reference = @gem ? nil : ENV['MRUBY_RANGE_CORE']
      reference_variants = {}
      if range_reference && rows.any? { |row| row[:file] == 'range.rb' }
        ok, v = command(range_reference, '--version')
        enc_ok, enc = command(range_reference, '-e', 'puts __ENCODING__')
        core_ok, core_result = command(range_reference, '-e', 'puts((1..).last.nil?)')
        raise 'MRUBY_RANGE_CORE must be mruby 4.0.0 UTF-8 without mruby-range-ext' unless ok && v.include?('mruby 4.0.0 ') && enc_ok && enc.strip == 'UTF-8' && core_ok && core_result.strip == 'true'
        reference_variants[:range_core] = {executable: range_reference, version: v.strip, encoding: enc.strip, configuration: 'tests/reference/core-range.rb: default gems except mruby-range-ext'}
      end
      language_reference = @gem ? nil : ENV['MRUBY_CORE_LANGUAGE']
      if language_reference && rows.any? { |row| row[:file] == 'codegen.rb' }
        ok, v = command(language_reference, '--version')
        enc_ok, enc = command(language_reference, '-e', 'puts __ENCODING__')
        core_ok, result = command(language_reference, '-e', 'begin; ``; rescue NotImplementedError; puts "core backtick"; end')
        raise 'MRUBY_CORE_LANGUAGE must be mruby 4.0.0 UTF-8 with unsupported IO popen' unless ok && v.include?('mruby 4.0.0 ') && enc_ok && enc.strip == 'UTF-8' && core_ok && result.strip == 'core backtick'
        reference_variants[:core_language] = {executable: language_reference, version: v.strip, encoding: enc.strip, configuration: 'tests/reference/core-language.rb: MRB_NO_IO_POPEN'}
      end
      rows.each_with_index do |row,index|
        next if row[:status] == "parse_error"
        unless (row[:top_level] || row[:guard] || row[:context]) && row[:code]
          row[:status]='context_required';next
        end
        unless row[:unsupported_helpers].empty?
          row[:status]='harness_unsupported';next
        end
        file=File.join(@out,"#{index}.rb");mrb=file.sub(/rb\z/,'mrb')
        body=row[:wrapper] || (row[:guard] ? "if #{row[:guard]}\n#{row[:code]}\nend" : row[:code])
        body="assert do\n#{body}\nend" if @gem == "mruby-class-ext"
        source=HARNESS+(@gem ? (NUMERIC_FILES.include?(row[:file]) ? NUMERIC_HARNESS : OBJECT_HARNESS) : NUMERIC_FILES.include?(row[:file]) ? NUMERIC_HARNESS : %w[kernel.rb argumenterror.rb].include?(row[:file]) ? KERNEL_HARNESS : OBJECT_FILES.include?(row[:file]) ? OBJECT_HARNESS : row[:file]=='hash.rb' ? HASH_HARNESS : (%w[string.rb array.rb].include?(row[:file]) ? STRING_HARNESS : ''))+"\n"+row[:setup]+"\n"+body+"\nputs 'CHIBURU_PROBE_PASS' if $probe_count > 0\n"
        if @gem == 'mruby-regexp'
          # Diagnostic message parameters do not change the predicates.
          source = source.sub(HARNESS + OBJECT_HARNESS, HARNESS + KERNEL_HARNESS + <<~'HELPERS')
            def assert_false(value, *labels); probe_check(value == false); end
            def assert_nil(value, *labels); probe_check(value.nil?); end
            def assert_not_nil(value, *labels); probe_check(!value.nil?); end
          HELPERS
        end
        source = "def assert(*labels); yield; end\n" + source if row[:file] == 'argumenterror.rb'
        source = "def skip(message=nil); puts 'CHIBURU_PROBE_SKIP'; raise RuntimeError, message || 'skipped'; end\n" + source if @gem || row[:file] == 'exception.rb'
        compiler_options = []
        if !@gem && row[:file] == 'exception.rb'
          compiler_options << '-g'
          mrb = mrb.sub(/\.mrb\z/, '-debug.mrb')
          row[:debug_info] = true
        end
        inputs = [file]
        if row[:file] == 'syntax.rb'
          # Separate compiler inputs keep __FILE__/__LINE__ unchanged even when
          # the assertion precedes all helper definitions in the upstream file.
          dir = File.join(@out, "syntax-#{row[:line]}")
          FileUtils.mkdir_p(dir)
          file = File.join(dir, 'syntax.rb')
          harness = File.join(dir, 'harness.rb')
          Chiburu.write(harness, HARNESS + OBJECT_HARNESS + "\n" + row[:setup], if_changed: true)
          source = "\n" * (row[:line] - 1) + row[:wrapper] + "\nputs 'CHIBURU_PROBE_PASS' if $probe_count > 0\n"
          inputs = [harness, file]
        end
        Chiburu.write(file,source,if_changed:true)
        unless File.file?(mrb) && inputs.all? { |input| File.mtime(mrb)>=File.mtime(input) } && File.mtime(mrb)>=File.mtime(ENV.fetch('MRBC'))
          ok,detail=command(ENV.fetch('MRBC'),*compiler_options,'-o',mrb,*inputs)
          unless ok;row.merge!(status:'compile_error',detail:detail[-1000..]||detail);next;end
        end
        row[:reference_context] = row[:file] == 'range.rb' && range_reference ? 'core_without_range_ext' : 'default'
        row[:reference_context] = 'core_language' if language_reference && row[:file] == 'codegen.rb'
        runner = case row[:reference_context]
        when 'core_without_range_ext' then range_reference
        when 'core_language' then language_reference
        else reference
        end
        ok,detail=command(runner,'-b',mrb)
        if detail.lines.any? { |line| line.strip == 'CHIBURU_PROBE_SKIP' }
          row.merge!(status:'reference_skipped',detail:detail.strip);next
        end
        unless ok && detail.lines.any? { |line| line.strip=='CHIBURU_PROBE_PASS' }
          row.merge!(status:'reference_not_passed',detail:detail[-1000..]||detail);next
        end
        begin
          bytes=File.binread(mrb)
          if bytes.bytesize>16384;row[:status]='capacity';next;end
          flags.merge(Features.new(bytes,real_host:true,range_ext: @gem ? ENV.fetch("CHIBURU_RANGE_EXT", "1") == "1" : false).configuration(File.join(@root,'runtime'),real_host:true,host_bridge:true))
          row[:bytecode]=mrb;row[:status]='ready';selected<<row
        rescue ArgumentError=>e
          row.merge!(status:'feature_unsupported',detail:e.message)
        end
      end
      wasm=File.join(@out,'probe.wasm')
      rust=[ENV.fetch('RUSTC'),*Tasks.rust_flags]
      rust.concat(['--extern',"libm=#{File.join(@root,'.build/libm.rlib')}"]) if flags.intersect?(Set.new(%w[op_integer_pow op_numeric_ceil op_numeric_floor op_numeric_round op_numeric_truncate op_numeric_divmod op_numeric_mod op_numeric_div op_numeric_ceildiv op_numeric_pow]))
      flags.sort.each { |flag| rust.concat(['--cfg',flag]) }
      raise 'probe VM compilation failed' unless system(*rust,File.join(@root,'runtime/src/lib.rs'),'-o',wasm)
      manifest=File.join(@out,'manifest.json');File.write(manifest,JSON.generate(selected))
      raise 'probe execution failed' unless system(ENV.fetch('NODE','node'),File.join(@root,'lib/chiburu/probe-runner.mjs'),wasm,manifest)
      measured=JSON.parse(File.read(manifest),symbolize_names:true)
      rows.each { |row| if row[:status]=='ready'; result=measured.find { |m|m[:file]==row[:file]&&m[:line]==row[:line] };row.merge!(result);end }
      report={range_ext: @gem ? ENV.fetch("CHIBURU_RANGE_EXT", "1") == "1" : false,vm_config: VMConfig.settings,scope: @gem ? "mruby 4.0.0 mrbgems/#{@gem}/test; unchanged isolated assertion bodies" : @selection ? "Selected mruby 4.0.0 assertion bodies: #{@selection}" : 'mruby 4.0.0 test/t; isolated assertion bodies with limited independent assertion adapter',reference:version.strip,reference_variants:reference_variants,reference_encoding:encoding.strip,source_files:Dir[File.join(@test_dir,"*.rb")].size, files_with_asserts:rows.map { |r|r[:file] }.uniq.size, observed_assert_calls:rows.size,counts:rows.group_by { |r|r[:status] }.transform_values(&:size),whole_suite_coverage_percent:nil,cases:rows.map { |r|r.reject { |key,_| %i[code setup bytecode wrapper].include?(key) } }}
      if @gem == 'mruby-regexp'
        report[:excluded_test_files] = %w[ascii_case.rb ascii_ctype.rb]
        report[:shared_helper] = {file: 'backtracking_stack.rb', sha256: Digest::SHA256.file(File.join(@test_dir, 'backtracking_stack.rb')).hexdigest}
        report[:source_revision] = ENV['MRUBY_SOURCE_REVISION']
      end
      Chiburu.write(File.join(@root,@gem ? "results/#{@gem}-probes.json" : @selection ? 'results/mruby-focused.json' : 'results/mruby-probes.json'),JSON.pretty_generate(report)+"\n")
      puts JSON.generate(report.reject { |key,_|key==:cases })
    end
  end
end
