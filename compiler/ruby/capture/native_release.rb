# frozen_string_literal: true

require_relative 'program_draft'
require_relative 'core_relocation'

module ChiburuPrototype
  module RubyIR
    # Link a native capture to the compiler's canonical request runtime.
    # The application keeps mrbc's IREP IDs. Only core IDs are relocated.
    class NativeRelease
      attr_reader :values

      def initialize(core, records, native)
        @data = Marshal.load(Marshal.dump(core))
        @native = native
        @writes = Hash.new { |h,k| h[k] = [] }
        @native.fetch("events").each do |_,_,action,receiver,key,*|
          @writes[receiver] << key if action == "write"
          @writes[receiver] << "@#{key.chop}" if action == "send" && /\A[a-zA-Z_]\w*=\z/.match?(key)
        end
        @graph = @native.fetch('graph')
        @nodes = @graph.fetch('nodes')
        @ids = {}.compare_by_identity
        @nodes.each { |key,row| @ids[row] = key }
        @names = @nodes.filter_map { |k,row| [row["name"],k.to_i] if row["name"] }.to_h
        @singleton_ids = @nodes.filter_map { |k,row| [row['attached'],k.to_i] if row['attached'] }.to_h
        @classes = @data.fetch('classes')
        @objects = @data.fetch('objects')
        @objects.reject! { |obj| obj['id'] == @data.fetch('root_app_id') }
        @object_base = @objects.map { |obj| obj['id'] }.max
        @synthetic = 0
        @class_base = @classes.values.map { |row| row['id'] }.max
        @next_method = @data.fetch('method_definition_tokens').values.max
        @values = {}
        @symbols = @data['symbols'].to_h { |entry| [entry['name'],entry['id']] }
        @frames = {}
        @cells = {}
        @parents = {}
        @slots = Hash.new { |h,k| h[k] = [] }
        index_frames(records)
        @refs = @objects.select { |o| o['kind']=='ClassRef' }.to_h { |o| [o['name'],{'ref'=>o['id']}] }
        link_core(records)
      end

      def build(bundle,plan, generated_path:, environment: {})
        # Keep the guest's explicit build configuration with its dedicated
        # facade. The shared core snapshot always starts with an empty ENV.
        if (facade = @objects.find { |row| row['guest_environment'] == 'initial-v1' })
          facade['environment_values'] = environment.dup
          @data.fetch('guest_environment')['keys'] = environment.keys.sort
        end
        @data['source_digest'] = Digest::SHA256.hexdigest(bundle.bytes)
        @data['source_loader'] = {
          'version'=>'callsite-loader-v1', 'entry_root'=>bundle.entry_root,
          'source_roots'=>bundle.source_roots, 'record_paths'=>bundle.record_sources.dup,
          'states'=>@native.fetch('loaded').to_h { |file| [file,'loaded'] },
          'plan'=>plan, 'bundle_digest'=>@data['source_digest'],
          'query_sites'=>[], 'environment_sites'=>[], 'autoloads'=>@graph.fetch('autoloads'), 'events'=>@graph.fetch('loader_events'),
          'core_apis'=>plan.fetch('core_apis')
        }
        loader = @data.fetch('source_loader')
        @data['loaded_features'] = loaded_features(loader.fetch('states'), plan.fetch('load_path'))
        loader['extensions'] = @graph.fetch('extensions')
        @data['extension_methods'] = @graph.fetch('extension_methods')
        @data['extension_methods'].each_key do |owner|
          base = owner.delete_prefix('SingletonClass:')
          next unless @names.key?(base)
          id = @names.fetch(base)
          if base != owner
            id = @singleton_ids.fetch(id)
          end
          type(id)
        end
        # The Wasm scanner implements the standard native extension only.
        scanner = @data['extension_methods']['StringScanner']
        if scanner && scanner.values.include?('strscan.so')
          @classes.fetch('StringScanner')['host_initialization_api'] = 'strscan'
        end
        loader['constant_reads'] = @native.fetch('events').filter_map do |id,pc,action,owner,key,result|
          next unless action == 'constant_read'
          {'irep'=>id, 'pc'=>pc, 'scope'=>node(owner)['name'], 'name'=>key, 'target'=>node(result)['name']}
        end
        register_sites(bundle,plan)
        @nodes.each_value do |row|
          next unless row['unlinked']
          raise Unsupported, "unlinked Ruby method #{class_name(row)}##{row['unlinked'].first}"
        end
        generated_methods(generated_path)
        struct_accessors
        %w[FrozenError IOError EOFError SystemCallError Errno Errno::EMFILE].each { |key| type(@names.fetch(key)) }
        if (process = @names['Process']) && node(process)['native_methods']&.include?('clock_gettime')
          @classes.fetch(type(process))['builtin'] = true
        end
        if (fiber = @names['Fiber']) && node(fiber)['native_methods']&.include?('current')
          @classes.fetch(type(fiber))['builtin'] = true
        end
        @data['string_export'] = @graph['export'] if @graph['export']
        @data['root_app_id'] = value(@graph.fetch('root')).fetch('ref')
        link_native_aliases
        @nodes.each do |idx,row|
          next unless row.key?('module')
          next if row.fetch('definitions',{}).empty? && !@generated.key?(idx) &&
                  row.fetch('aliases',{}).empty? && !row['visibility_overrides'] && !row['undefined_methods'] && !row['prepends'] && !(row['attached'] && row['includes']&.any?)
          owner = type(idx.to_i)
          @classes[owner]['prepends'] = row['prepends'].map { |id| type(id) } if row['prepends']
          @classes[owner]['undefined_methods'] = row['undefined_methods'] if row['undefined_methods']
          row.fetch('visibility_overrides',{}).each do |name,visibility|
            @data['method_visibility']["#{owner}##{name}"] = visibility
          end
          methods = row.fetch('definitions').merge(@generated.fetch(idx,{}))
          row.fetch('aliases',{}).each { |key,original| methods[key] ||= methods[original] if methods[original] }
          methods.each { |name,method| install(owner,name,method,row['visibility'].fetch(name,'public')) }
        end
        inherited_aliases
        @nodes.each do |idx,row|
          next unless row.key?('module')
          next if row.fetch('generated',{}).empty?
          owner = type(idx.to_i)
          row['generated'].each_key do |name|
            raise Unsupported, "missing generated method #{owner}##{name}" unless @data['methods'].key?("#{owner}##{name}")
          end
        end
        @data['extension_adapters'] = @graph.fetch('adapters').to_h do |name,selector|
          key = "SingletonClass:#{name}##{selector}"
          [key,@data.fetch('methods').fetch(key)]
        end
        # A class << self body has its own lexical constants even though
        # its class object has no Module#name.
        owners = @names.dup
        @singleton_ids.each_value do |id|
          row = node(id)
          owners[class_name(row)] = id if row['constants']&.any?
        end
        owners.each do |name,id|
          next unless @classes.key?(name)
          @owner=name
          cvars = node(id).fetch('class_variables',{})
          unless cvars.empty? || node(id).fetch('definitions',{}).empty?
            @classes[name]['class_variables'] = cvars.transform_values { |child| value(child) }
          end
          vars = node(id).fetch('ivars').slice(*@writes[id])
          @classes[name]['ivars'] = vars.transform_values { |child| value(child) } unless vars.empty?
          private_names = node(id).fetch('private_constants',[])
          @classes[name]['private_constants'] = private_names unless private_names.empty?
          node(id).fetch('constants',{}).each do |key,child|
            (@classes[name]['constants'] ||= {})[key] = value(child)
          end
        end
        globals = @graph.fetch('globals', {})
        unless globals.empty?
          @data['global_variables'] = globals.transform_values { |id| value(id) }
        end
        # Share the visible names inherited from an initialized superclass.
        # A missing parent in the core image (e.g. BasicObject) needs no
        # synthetic class. The child has a complete list in that case.
        @nodes.each_value do |row|
          names = row['instance_names']
          next unless names && (entry = @classes[class_name(row)])
          parent = node(row['superclass']) if row['superclass']
          base = class_name(parent) if parent && parent['instance_names']
          if base && @classes.key?(base) && @classes[base]['id'] == entry['super']
            inherited = parent.fetch('instance_names')
            entry['instance_names'] = {'base'=>base, 'add'=>names - inherited, 'hide'=>inherited - names}
          else
            entry['instance_names'] = {'add'=>names}
          end
        end
        ProgramDraft.new(@data)
      end

      private

      # A require_relative during initialization can satisfy a later require.
      # Check the actual load-path order before accepting a short spelling.
      def loaded_features(states, paths)
        features = {}
        roots = paths.map { |path| File.join(File.expand_path(path), '') }.uniq
        states.each_key do |path|
          next unless path.end_with?('.rb')
          features[path] = true
          roots.each do |root|
            next unless path.start_with?(root)
            name = path.delete_prefix(root)
            [name, name.delete_suffix('.rb')].each do |feature|
              selected, kind = SourceLoaderPlan.resolve_runtime('require', feature, paths)
              features[feature] = true if kind == 'ruby' && states.key?(selected)
            end
          end
        end
        features
      end

      # Bind before installing overrides. A CRuby primitive can have a
      # Ruby implementation in the linked core (for example Hash#to_h).
      def link_native_aliases
        @nodes.each do |idx,row|
          next unless row['native_aliases']
          owner = type(idx.to_i)
          row['native_aliases'].each do |name,binding|
            key = "#{owner}##{name}"
            source = type(binding.fetch('owner'))
            original = binding.fetch('name')
            base = "#{source}##{original}"
            if (body = @data['core_methods'][base])
              @data['methods'][key] = body
              @data['method_definition_names'][key] = original
              @data['method_definition_tokens'][key] = @data['method_definition_tokens'].fetch(base)
            else
              (@data['method_native_aliases'] ||= {})[key] = {'owner'=>source, 'name'=>original}
            end
            @data['method_visibility'][key] = row['visibility'].fetch(name,'public')
          end
        end
      end

      def inherited_aliases
        by_id = @classes.to_h { |name,entry| [entry['id'],name] }
        @nodes.each do |idx,row|
          next if row.fetch('aliases',{}).empty?
          owner = type(idx.to_i)
          row['aliases'].each do |name,original|
            key = "#{owner}##{name}"
            if (source = row.dig('definitions', name, 'alias_owner'))
              base = "#{type(source)}##{original}"
              @data['method_definition_names'][key] = original
              if @data['methods'][base] == @data['methods'][key]
                @data['method_definition_tokens'][key] = @data['method_definition_tokens'].fetch(base)
              end
              next
            end
            next if @data['methods'].key?(key) || @data['core_methods'].key?(key)
            inherited_owners(owner, by_id) do |ancestor|
              base = "#{ancestor}##{original}"
              if (id = @data['methods'][base] || @data['core_methods'][base])
                @data['methods'][key] = id
                @data['method_definition_names'][key] = original
                @data['method_definition_tokens'][key] = @data['method_definition_tokens'].fetch(base)
                @data['method_visibility'][key] = row['visibility'].fetch(name,'public')
                if (closure = @data.dig('method_closures',base))
                  @data['method_closures'][key] = closure
                end
                break
              end
            end
          end
        end
      end

      # The capture already splits Module#ancestors at each superclass.
      # Its prepend/include lists contain transitive modules in lookup order.
      def inherited_owners(owner, by_id)
        current = owner
        while current
          entry = @classes.fetch(current)
          entry.fetch('prepends', []).each { |mod| yield mod }
          yield current unless current == owner
          entry.fetch('includes', []).each { |mod| yield mod }
          current = by_id[entry['super']]
        end
      end

      def register_sites(bundle,plan)
        queries = %w[regexp_literal_lowering defined_constant_lowering].flat_map do |key|
          plan.fetch(key).flat_map { |file| file.fetch('expressions') }
        end.to_h { |row| [[row['source_path'],row['synthetic_name']],row] }
        loader = @data.fetch('source_loader')
        bundle.record_sources.each do |id,path|
          record = @data.fetch('ireps').fetch(id)
          record[:instructions].each do |ins|
            name = record[:symbols][ins[:args][1].to_i]
            if ins[:op].include?('SEND') && (row = queries[[path,name]])
              loader['query_sites'] << row.merge('irep'=>id,'pc'=>ins[:pc])
            elsif ins[:op]=='GETCONST' && name=='ENV'
              loader['environment_sites'] << {'irep'=>id,'pc'=>ins[:pc],'source_path'=>path}
            end
          end
        end
      end

      # Use the same private indexed slots as Struct classes created in a request.
      def struct_accessors
        records = @data.fetch('ireps')
        children = []
        @nodes.each do |id,row|
          row.fetch('struct_accessors',{}).each do |name,(index,write)|
            rid = records.length
            children << rid
            records << {id: rid, position: 0, nlocals: write ? 3 : 2, nregs: 3, rlen: 0, clen: 0,
              ilen: 9, catch_handlers: [], pool: [], symbols: ["$struct:#{index}"],
              local_names: write ? [nil,nil] : [nil], children: [], instructions: [
                {pc: 0, op: 'ENTER', args: [write ? 262144 : 0]},
                {pc: 4, op: write ? 'SETIV' : 'GETIV', args: [1,0]},
                {pc: 7, op: 'RETURN', args: [1]}
              ]}
            (@generated[id] ||= {})[name] = {'scope'=>[id.to_i], 'irep'=>rid}
          end
        end
        records[0] = records.first.merge(children: records.first[:children]+children) unless children.empty?
      end

      # Compile live accessor and string-eval definitions in one mrbc pass.
      # Link the method and closure IREPs without executing the source again.
      def generated_methods(source_path)
        @generated = {}
        @eval_procs = {}
        rows = @nodes.select { |_,row| !row.fetch('generated',{}).empty? }
        blocks = @nodes.flat_map do |owner,row|
          next [[owner,nil,row['eval_proc']]] if row['eval_proc']
          row.fetch('eval_blocks',{}).map { |name,block| [owner,name,block] }
        end.group_by { |_,_,block| block.fetch('frame') }
        return if rows.empty? && blocks.empty?
        declarations = rows.values.map { |row| row['generated'].values }
        blocks.each_value do |entries|
          locals = entries.first.last.fetch('locals')
          raise Unsupported, 'invalid eval locals' unless locals.all? { |n| /\A[[:lower:]_][[:alnum:]_]*\z/.match?(n) }
          declarations << locals.map { |n| "#{n} = nil" } + entries.map do |_,_,block|
            body = block.fetch('body')
            body.start_with?('->') ? "::Kernel.proc(&#{body})" : "::Kernel.proc #{body}"
          end
        end
        source = declarations.map { |lines| "class Generated\n#{lines.join("\n")}\nend" }.join("\n")
        Dir.mktmpdir('native-methods') do |dir|
          path = File.join(dir,'methods.rb')
          # Query tokens identify positions in the logical unit. Only
          # mrbc needs the temporary filename used for this invocation.
          lowering = DefinedConstantLowering.new(source_path,source)
          sites = lowering.manifest.to_h { |row| [row.fetch('synthetic_name'),row] }
          File.write(path,lowering.source)
          log,status = Open3.capture2e(ENV.fetch('MRBC'),'-o',path+'.mrb',path)
          raise Unsupported, log unless status.success?
          unit = RiteLite.new(File.binread(path+'.mrb')).records
          records = @data.fetch('ireps')
          offset = records.length
          unit.first[:children].take(rows.size).zip(rows.keys).each do |child,key|
            body = unit.fetch(child)
            @generated[key] = body[:instructions].filter_map do |ins|
              next unless ins[:op]=='TDEF'
              _,name,idx = ins[:args]
              selector = body[:symbols].fetch(name)
              scope = rows[key].dig('eval_scopes',selector) || [key.to_i]
              [selector,{'scope'=>scope,'irep'=>offset+body[:children].fetch(idx)}]
            end.to_h
          end
          unit.each do |r|
            r[:id] += offset
            @data['source_loader']['record_paths'][r[:id]] = source_path
            r[:instructions].each do |ins|
              next unless ins[:op].include?('SEND')
              site = sites[r[:symbols][ins[:args][1]]]
              next unless site
              @data['source_loader']['query_sites'] << site.merge('irep'=>r[:id],'pc'=>ins[:pc])
            end
            r[:children].map! { |id| id+offset }
          end
          unless blocks.empty?
            index_frames(unit,offset)
            blocks.values.each_with_index do |entries,i|
              parent = unit.fetch(unit.first[:children].fetch(rows.size+i)-offset)
              unless parent[:local_names] == entries.first.last['locals'] && parent[:children].size == entries.size
                raise Unsupported, 'cannot match eval closure registers'
              end
              entries.zip(parent[:children]).each do |(owner,name,block),id|
                unless name
                  @eval_procs[owner] = id
                  next
                end
                scope = @nodes.fetch(owner).fetch('eval_scopes').fetch(name)
                (@generated[owner] ||= {})[name] = {'scope'=>scope, 'irep'=>id, 'eval_frame'=>block.fetch('frame')}
              end
            end
          end
          records[0] = records.first.merge(children: records.first[:children]+[offset])
          records.concat(unit)
        end
      end

      def link_core(records)
        delta = records.length - 1
        core = CoreRelocation.relocate!(@data, delta)
        root = records.first
        @data['ireps'] = [root.merge(children: root[:children] + @data['core_records_roots']), *records.drop(1), *core]
      end

      def node(id)
        @nodes.fetch(id.to_s)
      end

      def class_name(row)
        return row["name"] if row["name"] && !row["name"].start_with?("#<")
        return "SingletonClass:#{class_name(node(row['attached']))}" if row['attached']
        "AnonymousClass#{@ids.fetch(row)}"
      end

      def type(id)
        row = node(id)
        name = class_name(row)
        return name if @classes.key?(name)
        parent = row['superclass'] && type(row['superclass'])
        entry = {'id'=>@class_base + 1 + id, 'super'=>parent && @classes.fetch(parent)['id']}
        if row['struct_members']
          entry['struct_members'] = row['struct_members']
          entry['struct_keyword_init'] = row['struct_keyword_init']
        end
        entry['native_methods'] = row['native_methods'] if row['native_methods']
        if row['monitor_core']
          entry['builtin'] = true
          entry['monitor_core'] = row.fetch('monitor_core')
        end
        entry['module'] = true if row['module']
        @classes[name] = entry
        includes = row.fetch('includes',[]).map { |mod| type(mod) }
        entry['includes'] = includes unless includes.empty?
        entry['prepends'] = row['prepends'].map { |child| type(child) } if row['prepends']
        if row['attached']
          base = type(row['attached'])
          entry["super"] = @classes.fetch("Class")["id"] if @classes.fetch(base)["module"]
          entry.merge!('singleton_of'=>base, 'frozen'=>false)
          @classes.fetch(base)['singleton_class'] = name
        else
          outer,_,key = name.rpartition('::')
          return name unless row["name"] == name
          return name unless outer.empty? || @classes.key?(outer) || @names.key?(outer)
          type(@names.fetch(outer)) unless outer.empty? || @classes.key?(outer)
          container = @classes.fetch(outer.empty? ? 'Object' : outer)
          (container['constants'] ||= {})[key] = class_ref(name)
        end
        name
      end

      def class_ref(name)
        @refs[name] ||= allocate_object({'kind'=>'ClassRef','name'=>name,'frozen'=>false}, @names[name])
      end

      # Tokens are stable across graph walks of the same Box. Keep their
      # IDs disjoint from linker-created environments, cells and helper objects.
      def allocate_object(row, token = nil)
        row['id'] = @object_base + (token ? 2 * token + 1 : 2 * (@synthetic += 1))
        @objects << row
        {'ref'=>row['id']}
      end

      def value(id)
        return @values[id] if @values.key?(id)
        row = node(id)
        if row.key?('value')
          if node(row['class_id'])['name']=='Symbol'
            return {'symbol'=>intern(row.fetch('value'))}
          end
          return row['value']
        end
        return class_ref(type(id)) if row.key?('module')
        klass = type(row.fetch('class_id'))
        obj = {'frozen'=>row.fetch('frozen')}
        obj['guest_fiber_current'] = true if row['guest_fiber_current']
        if klass.start_with?('OpenSSL::', 'Digest::')
          obj['opaque_extension_class'] = klass
        end
        ref = @values[id] = allocate_object(obj, id)
        obj['struct_values'] = value(row['struct_values']) if row['struct_values']
        if row['weak_entries']
          obj['weak_entries'] = row['weak_entries'].map { |key,child| [value(key),value(child)] }
        end
        case klass
        when 'String'
          obj.merge!('kind'=>'String','bytes'=>row.fetch('bytes'),'encoding'=>'binary','string_mode'=>row.fetch('string_mode'))
        when 'Range'
          obj.merge!('kind'=>'Range', 'begin'=>value(row.fetch('begin')), 'end'=>value(row.fetch('end')),
            'exclude_end'=>row.fetch('exclude_end'))
        when 'Array'
          obj.merge!('kind'=>'Array','elements'=>row.fetch('elements').map { |v| value(v) })
        when 'Hash'
          pairs = row.fetch('entries')
          obj.merge!('kind'=>'Hash','default_mode'=>row['default_proc'] ? 'proc' : 'value',
            'default'=>row['default'] && value(row['default']),
            'default_proc'=>row['default_proc'] && value(row['default_proc']),
            'ruby2_keywords_hash'=>false, 'compare_by_identity'=>false,
            'entries'=>pairs.map { |k,v| [value(k),value(v)] },
            'key_hashes'=>pairs.map { |k,_| key_hash(k) })
        when 'Proc'
          if row['eval_proc']
            irep = @eval_procs.fetch(id.to_s)
            row = row.merge('irep'=>irep, 'frames'=>[row.fetch('eval_proc').fetch('frame')])
          end
          # A saved block can be invoked with a different self and no
          # enclosing method. Constant lookup still starts at its definition.
          record_scope(row['irep'],row.fetch('scope'),'Object') if row['irep']
          closure(obj,row)
        else
          method = row['method']
          if klass == 'UnboundMethod' && row['generated']
            method = @generated.fetch(id.to_s).fetch(row['generated'].keys.fetch(0))
            record_scope(method.fetch('irep'),method.fetch('scope'),type(row.fetch('owner')))
          end
          if method
            selector = row.fetch('selector')
            obj['method_value'] = {'owner'=>type(row['owner']),'selector'=>selector,'irep'=>method.fetch('irep'),
              'bound'=>false,'receiver'=>nil,'body'=>method['closure'] && value(method['closure']),
              'native'=>false,'native_target'=>nil,'original_name'=>row['generated']&.keys&.first || selector,'ruby2_keywords'=>false,
              'definition_token'=>(@next_method += 1)}
          end
          ivars = row.fetch('ivars').transform_values { |v| value(v) }
          if klass == 'Regexp'
            # CRuby quotes / in interpolated regexp strings. The target
            # treats / as a literal. Consume escape pairs so a literal
            # backslash immediately before a slash is preserved.
            pattern = row.fetch('pattern').gsub(/\\./m) { |pair| pair == '\/' ? '/' : pair }
            source = allocate_object('kind'=>'String','bytes'=>pattern.unpack1('H*'),
              'encoding'=>'binary','string_mode'=>'utf8','frozen'=>true)
            ivars.merge!('@source'=>source,'@options'=>row.fetch('options'))
          end
          shapes = @data['shapes']
          slots = ivars.keys.sort
          shape = shapes.find { |s| s['ivars']==slots }
          unless shape
            shape = {'id'=>shapes.length+1,'ivars'=>slots}
            shapes << shape
          end
          obj.merge!('kind'=>'Instance','class'=>klass,'ivars'=>ivars,'shape_id'=>shape['id'])
        end
        ref
      end

      def intern(name)
        @symbols[name] ||= begin
          id = @data['symbols'].length + 1
          @data['symbols'] << {'id'=>id,'name'=>name}
          id
        end
      end

      # Request ABI uses a fixed 60-bit hash, independent of CRuby's seed.
      def key_hash(id, path=[])
        mask = (1 << 60) - 1
        row = node(id)
        case node(row['class_id'])['name']
        when 'String'
          [row.fetch('bytes')].pack('H*').bytes.reduce(2166136261) { |h,b| ((h ^ b)*16777619) & mask }
        when 'Integer' then ((row.fetch('value') << 3) | 1) & mask
        when 'Symbol' then (intern(row.fetch('value')) << 3) | 3
        when 'NilClass' then 0
        when 'TrueClass' then 6
        when 'FalseClass' then 2
        when "Array"
          raise Unsupported, "cyclic array hash key" if path.include?(id)
          row.fetch("elements").reduce(1469598103934665603) { |h,v| ((h ^ key_hash(v,path+[id]))*1099511628211) & mask }
        when 'Encoding' then value(id).fetch('ref')
        when 'Module','Class' then @classes.fetch(type(id))['id']
        else raise Unsupported, "unsupported native hash key #{id} #{node(row["class_id"])["name"]}"
        end
      end

      def index_frames(records,offset=0)
        records.drop(1).each { |r| r[:children].each { |c| @parents[c] = r[:id] } }
        records.each do |record|
          record[:instructions].each do |ins|
            _,slot,level = ins[:args]
            id = record[:id]
            case ins[:op]
            when 'GETUPVAR','SETUPVAR'
              (level+1).times { id = @parents[id] }
              requested = [slot]
            when 'ARGARY','BLKPUSH'
              # Implicit super and yield capture the enclosing arguments even
              # if no GETUPVAR reads them explicitly.
              depth = slot & 15
              next if depth.zero?
              depth.times { id = @parents[id] }
              block = 1 + (slot >> 11 & 63) + (slot >> 10 & 1) + (slot >> 5 & 31) + (slot >> 4 & 1)
              requested = ins[:op] == 'ARGARY' ? (1..block) : [block]
            else
              next
            end
            @slots[id] |= requested.select { |index| index < records.fetch(id-offset)[:nlocals] } if id
          end
        end
      end

      def environment(frames,scope)
        frame = frames.first
        return nil unless frame && scope
        return @frames[frame] if @frames.key?(frame)
        registers = node(frame).fetch('elements')
        sources = node(frame)['cell_sources']
        env = {'kind'=>'Env','scope_irep'=>scope,'closed'=>true}
        ref = @frames[frame] = allocate_object(env)
        env['parent'] = environment(frames.drop(1),@parents[scope])
        env['cells'] = @slots[scope].sort.map do |slot|
          v = registers[slot]
          source = sources&.at(slot) || [frame,slot]
          cell = @cells[source] ||= allocate_object('kind'=>'Cell','value'=>v && value(v))
          [slot,cell]
        end
        ref
      end

      def closure(obj,row)
        id = row['irep'] || raise(Unsupported,"unlinked native Proc #{@owner}")
        scope = @parents.fetch(id)
        frames = row.fetch('frames')
        env = environment(frames,scope)
        receiver = value(node(frames.first).fetch('elements').first)
        visibility = allocate_object('kind'=>'VisibilityScope','owner'=>nil,'default'=>'public',
                                     'self'=>receiver,'frozen'=>false)
        if (entry = row['method_entry'])
          owner, name = entry
          obj['defined_super_method_entry'] = "#{type(owner)}##{name}"
          obj['defined_super_method_name'] = name
        end
        obj.merge!('kind'=>'Closure','irep'=>id,'self'=>receiver,'env'=>env,'strict'=>row['strict'],
          'orphan'=>false,'creation_kind'=>'block','visibility_scope'=>visibility,
          'return_home'=>{'env'=>env,'scope_irep'=>scope,'scope_kind'=>'method','state'=>'inactive'},
          'return_guard_env'=>nil,'break_home'=>{'state'=>'inactive','scope_irep'=>scope})
      end

      def install(owner,name,method,visibility)
        key = "#{owner}##{name}"
        if method['closure']
          (@data['method_closures'] ||= {})[key] = value(method['closure'])
        elsif method['eval_frame']
          obj = {'frozen'=>false}
          (@data['method_closures'] ||= {})[key] = allocate_object(obj)
          closure(obj,{'irep'=>method.fetch('irep'),'frames'=>[method['eval_frame']],'strict'=>false})
        end
        id = method.fetch('irep')
        @data['methods'][key] = id
        @data['core_methods'].delete(key)
        @data['method_definition_tokens'][key] = (@next_method += 1)
        @data['method_definition_names'][key] = name
        @data['method_visibility'][key] = visibility
        record_scope(id,method.fetch('scope'),owner)
      end

      def record_scope(id,owners,owner)
        scope = owners.map { |v| type(v) }
        scope.pop if scope.last == 'Object'
        @data['irep_owners'][id.to_s] = scope.first || owner
        @data['irep_nesting'][id.to_s] = scope
      end
    end
  end
end
