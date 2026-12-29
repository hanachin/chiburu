# frozen_string_literal: true

require 'tmpdir'
require 'fileutils'
require_relative 'initialization_image'
require_relative '../chiburu/lib/proc_metadata'
require_relative '../chiburu/lib/source_loader_plan'

module ChiburuPrototype
  module RubyIR
    # Transpile the linked program. No guest frames, uncompiled Ruby files
    # or retry in the interpreter. A branch transfers to a basic block, never
    # to an opcode decoder.
    class NativeRite
      attr_reader :box, :environment

      def initialize(roots, records, plan, environment: {}, preload: [], internal_entry: false)
        @roots, @records, @plan = roots, records, plan
        @internal_entry = internal_entry
        @paths = {}
        @match_scopes = {}
        roots.each { |path, id| index(id, path) }
        unless Array === preload && preload.all? { |name| String === name && /\A(?:::)?[A-Z]\w*(?:::[A-Z]\w*)*\z/.match?(name) }
          raise ArgumentError, 'capture.preload_constants expects an array of constant paths'
        end
        @environment, @preload = environment, preload
        @defaults_by_name = plan.fetch('keyword_default_local_lowering', []).flat_map { |v| v.fetch('reads') }
                                .to_h { |s| [s.fetch('synthetic_name'),s] }
        @lowerings = plan.fetch('defined_constant_lowering').flat_map { |v| v['expressions'] }
                         .to_h { |s| [s['synthetic_name'],s] }
      end

      def capture(release: false)
        raise ArgumentError, 'start Ruby with RUBY_BOX=1' unless defined?(Ruby::Box) && Ruby::Box.enabled?
        @box = Ruby::Box.new
        Dir.mktmpdir('chiburu-native') do |dir|
          # rb_require in a C extension bypasses the generated SEND helper.
          # Supply only tiny entry points into already compiled RITE bodies.
          %w[strscan/strscan digest psych/syntax_error].each do |feature|
            path = @roots.keys.find { |key| key.end_with?("/#{feature}.rb") }
            next unless path
            shim = File.join(dir,"#{feature}.rb")
            FileUtils.mkdir_p(File.dirname(shim))
            File.write(shim, "NativeRiteRuntime.load_unit(#{path.dump})\n")
          end
          file = File.join(dir, 'units.rb')
          File.write(file, source)
          @box.eval(<<~RUBY)
            $LOAD_PATH.unshift(#{dir.dump})
            NativeRiteGuard = TracePoint.new(:script_compiled) do |tp|
              file = tp.instruction_sequence.path
              # Dynamic eval (e.g. Forwardable) also carries a filename.
              if tp.eval_script
                NativeRiteRuntime.remember_eval(tp.instruction_sequence, tp.eval_script) if defined?(NativeRiteRuntime)
                next
              end
              next if file.start_with?(#{(dir + '/').dump})
              raise LoadError, "uncompiled Ruby file: \#{file}"
            end
            NativeRiteGuard.enable
          RUBY
          begin
            @box.load(file)
            @box.eval('NativeRiteRuntime.wrap_for_release') if release && release != :project
          ensure
            @box.eval("NativeRiteGuard.disable; $LOAD_PATH.delete(#{dir.dump})")
          end
        end
        snapshot(release: release)
      end

      def append(roots, records)
        raise Invalid, 'existing RITE roots moved' unless @roots.all? { |path, id| roots[path] == id }
        added = roots.reject { |path, _| @roots.key?(path) }
        extension = self.class.new(added, records, @plan)
        @box.eval(extension.source(append: true))
        @roots, @records = roots, records
      end

      def fire(row)
        runtime = @box.eval('NativeRiteRuntime')
        guard = @box.eval('NativeRiteGuard')
        pc = guard.enable { runtime.fire_pending(*row.values_at('owner', 'name', 'feature', 'path', 'require')) }
        return false unless row['require'] && Integer === pc

        # A missing dependency can be retried inside the suspended generator
        # only before any guest effects, including rescue and ensure bodies.
        root = @records.fetch(@roots.fetch(row.fetch('path')))
        root.fetch(:catch_handlers).empty? && root.fetch(:instructions).all? do |ins|
          ins[:pc] > pc || ins[:op] == 'STRING' ||
            (ins[:op] == 'SSEND' && ins[:args].last == 1 &&
              %w[require require_relative].include?(root[:symbols][ins[:args][1]]))
        end
      end

      def snapshot(release:)
        app, loaded, events, objects, graph = @box.eval('NativeRiteRuntime.result')
        # Keep IDs in the same space as the linked bytecode. This snapshot
        # uses the native graph schema, not the request arena's heap ABI.
        native = {'version'=>1, 'source_roots'=>@roots, 'loaded'=>loaded,
                  'events'=>events, 'graph'=>graph}
        if release
          # Check the original site before relocation, without constructing
          # an instruction catalog for the temporary Box graph.
          events.each do |id, pc, *|
            record = @records.fetch(id)
            site = record[:instructions].bsearch { |row| row[:pc] >= pc }
            raise Invalid, "invalid native site #{id}:#{pc}" unless record[:id] == id && site && site[:pc] == pc
          end
          return RuntimeImport.copy(native)
        end
        program = Program.from_runtime({'ireps'=>@records, 'native_rite'=>native})
        events.each { |id, pc, *| program.instruction(id, pc) }
        { box: @box, app: app, loaded: loaded, events: events, objects: objects,
          graph: graph, program: program }
      end

      # Some standard libraries select a native component by name at
      # initialization (e.g. Digest.const_missing). Only publish installed
      # siblings that win normal require resolution on the captured path.
      def native_components(path)
        root = RbConfig::CONFIG.fetch('rubylibdir') + '/'
        return {} unless path.start_with?(root) && path.end_with?('.rb')
        stem = path.delete_prefix(root).delete_suffix('.rb')
        arch = RbConfig::CONFIG.fetch('archdir')
        suffix = ".#{RbConfig::CONFIG.fetch('DLEXT')}"
        Dir.glob("#{stem}/*#{suffix}", base: arch).filter_map do |file|
          name = file.delete_suffix(suffix)
          selected, kind = SourceLoaderPlan.resolve_runtime('require', name, @plan.fetch('load_path'))
          [name, selected] if kind == 'native' && selected == File.realpath(File.join(arch,file))
        end.to_h
      end

      def source(append: false)
        @observe_edits = ENV['CHIBURU_EDIT_SESSION'] == '1'
        wrappers = {}
        files = @plan.fetch('files').to_h do |unit|
          features = unit.fetch('callsites').filter_map do |site|
            [site['feature'], site['resolved_path'] || site['resolution']] if site['feature']
          end
          if @roots.key?(unit['path']) && unit.fetch('callsites').any? { |site| site['kind'] == 'require' && !site['literal'] }
            components = native_components(unit.fetch('path'))
            components.each_value { |dest| wrappers[dest] = unit['path'] }
            features = components.merge(features.to_h)
          end
          [unit['path'], features.to_h]
        end
        code = +''
        unless append
          code << File.read(File.join(__dir__, 'native_rite_runtime.rb'))
          code << File.read(File.join(__dir__, 'native_source.rb'))
          code << File.read(File.join(__dir__, 'staged_runtime.rb'))
        end
        code << "\nmodule ::NativeRiteRuntime\n"
        define = lambda do |name, value|
          code << (append ? "#{name}.merge!(#{value.inspect})\n" : "#{name} = #{value.inspect}\n")
        end
        code << "ENTERED = {}\n" if !append && @observe_edits
        define.call('ROOTS', @roots)
        define.call('NATIVE_WRAPPERS', wrappers)
        define.call('FEATURES', files.slice(*@roots.keys))
        define.call('ENVIRONMENT', @environment) unless append
        specs = @paths.keys.to_h do |id|
          first = @records.fetch(id).fetch(:instructions).first
          [id, first[:op] == 'ENTER' ? first[:args].first : 0]
        end
        define.call('SPECS', specs)
        # The forwarding wrappers have a rest parameter, irrespective of the
        # guest signature. Reflect on the original mrbc entry when requested.
        signatures = {}
        @paths.each_key do |id|
          record = @records.fetch(id)
          record[:instructions].each do |ins|
            next unless ins[:op] == 'TDEF' || ins[:op] == 'SDEF'
            child = record[:children].fetch(ins[:args].last)
            method = @records.fetch(child)
            next unless method[:local_names] && method[:instructions].first[:op] == 'ENTER'
            signatures[child] = ProcMetadata.parameters(method, true)
          end
        end
        define.call('PARAMETERS', signatures)
        @frames = {}
        @paths.each { |id,path| code << function(@records.fetch(id), path) }
        define.call('SOURCE_PATHS', @roots.invert)
        define.call('SOURCE_FRAMES', @frames)
        return code << "end\n" if append
        code << "before = $LOADED_FEATURES.dup\n"
        @plan.fetch('initialization_features').each { |item| code << "load_unit(#{item.fetch('path').dump})\n" }
        code << "load_unit(#{@plan.fetch('entry').dump})\n"
        @preload.each { |name| code << "preload(#{name.dump})\n" }
        code << <<~'CODE'
          originals = ($LOADED_FEATURES - before).grep(/\.rb\z/).reject { |file| file.start_with?(__dir__ + '/') || @loaded.key?(file) }
          raise LoadError, "uncompiled Ruby loaded: #{originals.inspect}" unless originals.empty?
          end
        CODE
      end

      private

      BACKREF = /\A\$(?:[1-9]\d*|[~&+`'])\z/
      MATCH_CALLS = %w[scan match =~ === [] slice index rindex sub sub! gsub gsub! last_match].freeze

      def index(id, path, outer = [])
        @paths[id] = path
        record = @records.fetch(id)
        @lexical_parents ||= {}
        @lexical_parents[id] = outer
        @match_scopes[outer.last || id] = true if record[:symbols].include?('last_match')
        blocks = record[:instructions].filter_map do |ins|
          if %w[GETGV SETGV].include?(ins[:op]) && BACKREF.match?(record[:symbols][ins[:args][1]])
            @match_scopes[outer.last || id] = true
          end
          record[:children][ins[:args][1]] if %w[BLOCK LAMBDA].include?(ins[:op])
        end
        record[:children].each { |child| index(child,path,blocks.include?(child) ? [id,*outer] : []) }
      end

      # Only sites which use a Ruby binding need the LVAR-to-register map.
      def eval_locals
        locals = {}
        [@record[:id], *@lexical_parents.fetch(@record[:id])].each_with_index do |id,depth|
          Array(@records.fetch(id)[:local_names]).each_with_index do |name,index|
            next unless name && /\A[[:lower:]_][[:alnum:]_]*\z/.match?(name)
            locals[name.to_sym] ||= [depth,index+1]
          end
        end
        locals.inspect
      end

      def signed(x, bits = 16)
        x >= 1 << (bits-1) ? x - (1 << bits) : x
      end

      def function(record, path)
        @record = record
        id = record.fetch(:id)
        ins = record.fetch(:instructions)
        handlers = record.fetch(:catch_handlers)
        targets = handlers.to_h { |h| [h[:target],true] }
        ins.each_with_index do |i,k|
          if i[:op].start_with?('JMP')
            targets[ins.fetch(k+1)[:pc] + signed(i[:args].last)] = true
          elsif i[:op] == 'ENTER' && (opt = (i[:args][0] >> 13) & 31) > 0
            @defaults = ins[k+1,opt+1].map { |j| j[:pc] }
            @defaults.each { |pc| targets[pc] = true }
          end
        end
        # A transpiled block is a separate Ruby method, but shares the
        # defining method's match variables through all nested blocks.
        @matches = @match_scopes && @match_scopes[@lexical_parents.fetch(id).last || id]
        initial_match = @matches && @match_scopes[id] ? '[nil]' : 'nil'
        out = +"def self.f#{id}(s,scope,up=[],args=[],kw={},blk=nil,mid=nil,home=nil,escape=nil,matches=#{initial_match})\n"
        out << "ENTERED[#{id}]=true\n" if @observe_edits
        out << "path=#{path.dump}; r=[s]; owner=scope.first; here=Object.new; strict=home.nil?; home ||= here\n"
        out << "catch(here) do\n"
        out << "last_error=ex=nil; pc=0\nwhile true\nbegin\ncase pc\nwhen 0\n" unless targets.empty?
        # Map instruction lines relative to the Ruby method definition.
        # Each linked file has its own root, including later autoloads.
        points = record.fetch(:debug_source_maps, []).flat_map { |map| map.fetch('points') }
        changes = []
        cursor = 0
        offset = out.count("\n")
        ins.each_with_index do |i,k|
          pc = i[:pc]
          if targets[pc] && k > 0
            out << "pc=#{pc}; next\nwhen #{pc}\n"
            offset += 2
          end
          unless handlers.empty?
            out << "site=#{pc}\n"
            offset += 1
          end
          while cursor < points.length && points[cursor].first <= pc
            line = points[cursor].last
            cursor += 1
          end
          changes << [offset, line] if line && changes.last&.last != line
          statement = emit(i,ins[k+1])
          out << statement << "\n"
          offset += 1 + statement.count("\n")
        end
        unless changes.empty? || (@internal_entry && path == @plan['entry'])
          parents = @lexical_parents.fetch(id)
          @frames[id] = [@roots.fetch(path), parents.last, parents.length, changes]
        end
        unless targets.empty?
          out << "else raise 'invalid jump'\nend\nbreak\n"
          unless handlers.empty?
            out << "rescue Exception => error\nlast_error=ex=error\n"
            handlers.reverse_each { |h| out << "if (#{h[:begin]}...#{h[:end]}).cover?(site); pc=#{h[:target]}; next; end\n" }
            out << "raise\n"
          end
          out << "end\nend\n"
        end
        out << "end\nend\n"
      end

      def emit(i, following)
        op = i[:op]
        a,b,c = i[:args]
        x = "r[#{a}]"
        y = "r[#{a.to_i+1}]"
        name = @record[:symbols][b.to_i]
        key = name&.to_sym.inspect
        id = @record[:id]
        site = "#{id},#{i[:pc]}"
        value = case op
        when 'STOP','NOP' then return ''
        when 'ENTER'
          line = +''
          line << 'args=append_options(args,kw,mid) unless kw.empty?; ' if (a & 126).zero?
          line << "n=bind_args(r,args,kw,blk,strict,#{a})"
          line << "; pc=#{@defaults.inspect}.fetch(n); next" if (a >> 13) & 31 > 0
          return line
        when 'KEY_P' then "kw.key?(#{key})"
        when 'KARG' then "kw.delete(#{key}) { raise ArgumentError, 'missing keyword' }"
        when 'KEYEND' then return "raise ArgumentError, kw.inspect unless kw.empty?"
        when 'MATCHERR' then return "raise NoMatchingPatternError, 'pattern not matched' unless #{x}"
        when 'RETURN' then return "return #{x}"
        when 'RETNIL' then return 'return nil'
        when 'RETSELF' then return 'return s'
        when 'BREAK' then return "throw(escape || here,#{x})"
        when 'ERR'
          message = [@record[:pool].fetch(a).fetch(:bytes)].pack('H*')
          return "raise LocalJumpError, #{message.dump}"
        when 'RETURN_BLK' then return "throw(home,#{x})"
        when 'MOVE' then "r[#{b}]"
        when 'LOADSELF' then 's'
        when 'LOADTRUE','LOADFALSE','LOADNIL' then op[4..].downcase
        when 'LOADSYM' then key
        when 'LOADI__1' then '-1'
        when /\ALOADI_\d/ then op[-1]
        when 'LOADINEG' then (-b).to_s
        when 'LOADI8','LOADI16' then signed(b).to_s
        when 'LOADI32' then signed(b*65536+c,32).to_s
        when 'LOADL','STRING'
          p = @record[:pool].fetch(b)
          p[:bytes] ? [p[:bytes]].pack('H*').dump + ".dup.force_encoding('UTF-8')" : (p[:integer] || p.fetch(:float)).inspect
        when "ARRAY" then b.zero? ? "[]" : "r[#{a},#{b}]"
        when 'HASH' then "Hash[*r[#{a},#{2*b}]]"
        when 'HASHADD' then return b.times.map { |i| "#{x}[r[#{a+1+i*2}]]=r[#{a+2+i*2}]" }.join('; ')
        when 'HASHCAT' then "#{x}.merge(#{y})"
        when 'AREF' then "(Array === r[#{b}] ? r[#{b}][#{c}] : #{c.zero? ? "r[#{b}]" : 'nil'})"
        when 'APOST' then return "r[#{a},#{1+c}]=split_array(#{x},#{b},#{c})"
        when 'ARRAY2' then "r[#{b},#{c}]"
        when 'ARYCAT' then "Array(#{x}) + [*#{y}]"
        when "ARYSPLAT" then "[*#{x}]"
        when 'ARYPUSH' then "#{x}.concat(r[#{a+1},#{b}])"
        when 'GETIDX'
          @matches ? "(String === #{x} && Regexp === #{y} ? match_send(#{x},:[],[#{y}],nil,matches) : #{x}[#{y}])" : "#{x}[#{y}]"
        when 'SETIDX' then return "stage_guard(#{x},:[]=,[#{y},r[#{a+2}]]) if @stage; #{x}[#{y}]=r[#{a+2}]"
        when 'INTERN' then "#{x}.to_sym"
        when 'STRCAT' then "#{x} + #{y}.to_s"
        when 'RANGE_INC','RANGE_EXC' then "Range.new(#{x},#{y},#{op=='RANGE_EXC'})"
        when 'ADDILV','SUBILV' then "#{x} #{op=='ADDILV' ? '+' : '-'} #{c}"
        when 'ADDI','SUBI' then "#{x} #{op=='ADDI' ? '+' : '-'} #{b}"
        when 'ADD','SUB','MUL','DIV','LT','LE','GT','GE','EQ'
          "#{x} #{%w[+ - * / < <= > >= ==][%w[ADD SUB MUL DIV LT LE GT GE EQ].index(op)]} #{y}"
        when 'GETCONST' then "record(#{site},:constant_read,owner,#{key},resolve(scope,#{key}))"
        when 'GETMCNST' then "record(#{site},:constant_read,#{x},#{key},constant(#{x},#{key}))"
        when 'SETCONST','SETMCNST' then return "set_const(#{site},#{op=='SETCONST' ? 'owner' : y},#{key},#{x})"
        when 'GETIV' then "read_iv(#{site},s,#{key})"
        when 'SETIV' then return "write_iv(#{site},s,#{key},#{x})"
        when 'GETCV' then "owner.class_variable_get(#{key})"
        when 'SETCV' then return "owner.class_variable_set(#{key},#{x})"
        when 'GETGV','SETGV'
          raise NotImplementedError, name unless name.match?(/\A\$(?:[a-zA-Z_0-9]+|[!&+~`'?:,;=<>.\/\\$*"])\z/)
          if op == 'SETGV'
            return "matches[0]=($~ = #{x})" if name == '$~'
            # Keep Ruby's own global for subsequent reads in the Box. Only
            # application globals are roots of the saved request heap.
            return "@globals[#{name.dump}]=(#{name}=#{x})" if name.match?(/\A\$[a-zA-Z_]\w*\z/) && name != '$_'
            return "#{name}=#{x}"
          end
          if name == '$*'
            '::NativeRiteRuntime::ARGUMENTS'
          else
            BACKREF.match?(name) ? "($~ = matches[0]; #{name})" : name
          end
        when 'GETUPVAR' then "up.fetch(#{c})[#{b}]"
        when 'SETUPVAR' then return "up.fetch(#{c})[#{b}]=#{x}"
        when 'OCLASS' then 'Object'
        when 'TCLASS' then 'owner'
        when 'SCLASS' then "record(#{site},:singleton_class,#{x},nil,#{x}.singleton_class)"
        when 'CLASS','MODULE' then "open_type(#{site},#{x} || owner,#{key},#{op=='CLASS' ? "(#{y} || Object)" : "nil"})"
        when 'EXEC' then "class_body(#{x},#{@record[:children].fetch(b)},scope)"
        when 'TDEF','SDEF'
          "install(#{site},#{op=='SDEF' ? "#{x}.singleton_class" : 'owner'},#{key},#{@record[:children].fetch(c)},scope)"
        when 'ALIAS' then return "install_alias(owner,#{@record[:symbols].fetch(a).to_sym.inspect},#{key})"
        when 'UNDEF' then return "owner.send(:undef_method,#{@record[:symbols].fetch(a).to_sym.inspect})"
        when 'BLOCK','LAMBDA'
          "closure(#{@record[:children].fetch(b)},s,scope,[r,*up],mid,#{op=='BLOCK' ? 'home' : 'nil'},matches)"
        when 'BLKPUSH'
          level = b & 15
          level.zero? ? 'blk' : "up[#{level-1}][#{1+(b>>11&63)+(b>>10&1)+(b>>5&31)+(b>>4&1)}]"
        when 'BLKCALL' then "#{x}.call(*r[#{a+1},#{b}])"
        when 'ARGARY' then return "#{x}=args.dup; r[#{a+1},#{(b>>4&1)+1}]=#{b&16==0 ? '[blk]' : '[kw,blk]'}"
        when 'SEND','SEND0','SENDB','SSEND','SSEND0','SSENDB','SUPER'
          recv = op.start_with?('SS') || op=='SUPER' ? 's' : x
          selector = op=='SUPER' ? ':super' : key
          if %w[raise fail].include?(name) && op=="SSEND0" && !@record[:catch_handlers].empty?
            "(last_error ? raise(last_error) : raise)"
          elsif (info=@lowerings[name]) && op!='SUPER'
            defined_expression(info,a)
          elsif op != 'SUPER' && (info = @defaults_by_name[name])
            slot = @record[:local_names].index(info.fetch('local_name'))
            raise NotImplementedError, name unless slot && info['depth'].zero?
            "r[#{slot+1}]"
          elsif op != 'SUPER' && name&.start_with?('__chiburu_implicit_super_block_')
            'blk'
          elsif op != 'SUPER' && name&.start_with?('__chiburu_regexp_literal_')
            "Regexp.new(#{y},r[#{a+2}])"
          else
            context = if op != 'SUPER' && %w[eval binding class_eval module_eval].include?(name)
              ",[s,scope,up,#{eval_locals}]"
            elsif @matches && op != 'SUPER' && MATCH_CALLS.include?(name)
              ',nil,matches'
            end
            "invoke(#{site},path,#{recv},#{selector},r,#{a},#{op=='SUPER' ? b : c.to_i},#{op.end_with?('B') || op=='SUPER'},mid,blk#{context})"
          end
        when /\AJMP/
          condition = {'JMPIF'=>x,'JMPNOT'=>"!#{x}",'JMPNIL'=>"#{x}.nil?"}.fetch(op,'true')
          return "if #{condition}; pc=#{following[:pc]+signed(i[:args].last)}; next; end"
        when "EXCEPT" then return "#{x}=ex; ex=nil"
        when 'RESCUE' then return "r[#{b}]=r[#{b}] === #{x}"
        when 'RAISEIF' then return "raise #{x} if #{x}"
        else raise NotImplementedError, "IREP #{id} pc #{i[:pc]}: #{op}"
        end
        "#{x}=#{value}"
      end

      def defined_expression(info,a)
        case info['kind']
        when 'defined_instance_variable' then "(s.instance_variable_defined?(#{info['instance_variable'].dump}) ? 'instance-variable' : nil)"
        when 'defined_class_variable' then "(owner.class_variable_defined?(#{info['class_variable'].dump}) ? 'class variable' : nil)"
        when "defined_method_call"
          receiver = info["constant_segments"] ? "resolve(scope,#{info["constant_segments"].join("::").dump})" : "r[#{a+4}].call"
          "((#{receiver}.respond_to?(#{info["method"].dump}) ? %q(method) : nil) rescue nil)"
        else "defined_constant(scope,#{(info['constant'] || info['constant_path']).dump})"
        end
      end
    end
  end
end
