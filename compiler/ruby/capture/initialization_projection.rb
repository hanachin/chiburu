# frozen_string_literal: true
require_relative 'initialization_image'
module ChiburuPrototype
 module RubyIR
  # Projection into the IR image builder, never a serialized snapshot.
  # Original feature checks and publication order are intentionally preserved.
  module InitializationProjection
    STRING_APIS=%w[split length size bytesize getbyte setbyte byteslice bytesplice [] []= slice slice! b dup clone empty? ascii_only? encoding force_encoding encode encode! to_s to_str + * << concat append_as_bytes prepend replace initialize_copy clear +@ -@ index rindex byteindex byterindex include? start_with? end_with? partition rpartition delete_prefix delete_prefix! delete_suffix delete_suffix! insert reverse reverse! upcase upcase! downcase downcase! capitalize capitalize! swapcase swapcase! casecmp casecmp? lstrip lstrip! rstrip rstrip! strip strip! chop chop! chomp chomp! ljust rjust center bytes chars codepoints ord chr lines count delete delete! squeeze squeeze! tr tr! tr_s tr_s! sub sub! gsub gsub! succ succ! next next! to_i to_f hex oct dump to_sym intern each_byte each_char each_codepoint each_line upto].freeze
    ARRAY_EXT_ENUMS=%w[each each_index map collect map! collect! select filter reject reverse_each delete_if reject! keep_if select! filter! bsearch bsearch_index permutation combination repeated_combination repeated_permutation find rfind sort_by sort_by!].freeze
    def project_legacy_keys(data)
      return data unless @key_shadow_sources && !@key_shadow_sources.empty?
      # Legacy ID relocation at the output boundary; preserve its recursive
      # rewrite semantics for all fields, not only the object list.
      InitializationImage.new(legacy_key_id_view(data.fields))
    end
    def project_init_apis
      result=project_loader
      if result.fetch('objects').any?{|object|object['kind']=='Instance' && object['class']=='Thread::Backtrace::Location'}
        raise Unsupported,'caller_locations objects are initialization-only and cannot be saved'
      end
      result['initialization_eval_units']=@initialization_eval_units.dup if @initialization_eval_units && !@initialization_eval_units.empty?
      if @initialization_only_api_sites && !@initialization_only_api_sites.empty?
        result['source_loader'] ||= {}
        result['source_loader']['initialization_only_api_sites']=@initialization_only_api_sites.uniq
      end
      result
    end
    def project_loader
      data = project_fixed
      if @source_loader_roots
        data['source_loader'] = {
          'version' => 'callsite-loader-v1',
          'entry_root' => @source_loader_entry,
          'source_roots' => @source_loader_roots,
          'record_paths' => @source_loader_record_paths,
          'query_sites' => @source_loader_call_sites.filter_map do |(irep, pc), row|
            next unless row && (row['kind'].to_s.start_with?('defined_') || row['kind']=='regexp_literal')
            row.merge('irep'=>irep, 'pc'=>pc)
          end.sort_by { |row| [row['irep'], row['pc']] },
          'environment_sites' => @rite.records.flat_map do |record|
            record[:instructions].filter_map do |ins|
              next unless ins[:op]=='GETCONST' && record[:symbols][ins[:args][1]]=='ENV'
              path=@source_loader_record_paths[record[:id]]
              {'irep'=>record[:id],'pc'=>ins[:pc],'source_path'=>path,
                'line'=>(path ? source_loader_line(record,ins[:pc],path) : nil)}
            end
          end,
          'states' => @source_loader_states.transform_values(&:to_s),
          'events' => @source_loader_events.dup,
          'autoloads' => @source_autoloads.map { |(owner, name), entry| entry.reject { |key, _| key == 'state' }.merge('owner'=>owner,'name'=>name) },
          'host_initialization' => {
            'scope'=>'capture initialization only',
            'bridged_apis'=>{'strscan'=>{
              'methods'=>%w[new string string= eos? pos pos= getch peek scan scan_until []],
              'string_identity'=>'StringScanner#string returns the original guest String reference; mutable byte changes are synchronized before each bridged call',
              'positions'=>'host StringScanner byte positions (CRuby oracle tested with UTF-8)',
              'request_runtime'=>'static AOT creates request-local scanners in Wasm; initialization host pointers cannot be serialized'
            }}
          },
          'core_apis' => Array(@source_loader_plan_core_apis),
          'native_extensions' => 'explicitly unsupported when executed'
        }
        if data.fetch('objects', []).any? { |object| object['kind'] == 'HostStringScanner' }
          raise Unsupported, 'host StringScanner instance remains reachable from capture roots and cannot be serialized'
        end
      end
      data
    rescue Unsupported => error
      if error.message.include?('unsupported saved object kind HostStringScanner')
        raise Unsupported, 'host StringScanner instance remains reachable from capture roots and cannot be serialized'
      end
      raise
    end
    def project_fixed
      project_definitions.tap do |data|
        data['core_fixed_definitions']=@core_fixed_definitions if @core_fixed_definitions && !@core_fixed_definitions.empty?
        data['core_intrinsic_linkage']=@core_intrinsic_linkage if @core_intrinsic_linkage
      end
    end
    def project_definitions
      @object_graph_used=true if !@global_variables.empty? || @classes.values.any?{|entry|entry['module'] || entry['constants'] || entry['class_variables'] || entry['ivars']} || !@method_native_aliases.empty? || !@method_closures.empty?
      data=project_constants
      if @installed_core_methods
        core=@installed_core_methods.select{|name,id|data['methods'][name]==id}
        data['methods']=data['methods'].reject{|name,id|core[name]==id}
        data['core_methods']=core unless core.empty?
      end
      data['core_records_roots']=@installed_core_roots.dup if @installed_core_roots
      data['method_closures']=@method_closures.dup unless @method_closures.empty?
      data['method_definition_names']=@method_definition_names.dup unless @method_definition_names.empty?
      data['method_definition_tokens']=@method_definition_tokens.dup unless @method_definition_tokens.empty?
      data['method_ruby2_keywords']=@method_ruby2_keywords.dup unless @method_ruby2_keywords.empty?
      data['irep_ruby2_keywords']=@irep_ruby2_keywords.dup unless @irep_ruby2_keywords.empty?
      data['global_variables']=@global_variables.dup unless @global_variables.empty?
      data['guest_environment']={'version'=>1,'keys'=>@guest_environment_values.keys.sort,
        'runtime_injection'=>'not_implemented'} if @guest_environment_ref
      data['method_native_aliases']=Marshal.load(Marshal.dump(@method_native_aliases)) unless @method_native_aliases.empty?
      data['irep_nesting']=@record_nesting.transform_keys(&:to_s) unless @record_nesting.empty?
      data['irep_owners']=@record_owners.transform_keys(&:to_s) unless @record_owners.empty?
      data
    end
    def project_constants
      data=project_visibility
      data['scalar_constants']=@scalar_constants.dup unless @scalar_constants.empty?
      data
    end
    def project_visibility
      data=project_array_initialize
      data['method_visibility']=@method_visibility.dup if @visibility_profile
      data
    end
    def project_array_initialize
      native_blocks=@rite.records.any? do |record|
        record[:instructions].any?{|ins|(%w[SEND SEND0 SENDB].include?(ins[:op]) && record[:symbols][ins[:args][1]]=='initialize') || (ins[:op]=='SENDB' && record[:symbols][ins[:args][1]]=='new' && record[:symbols].include?('Array')) || (ins[:op]=='LOADSYM' && record[:symbols][ins[:args][1]]=='initialize')}
      end
      if native_blocks
        @object_graph_used=true
        closure_class_contract!
      end
      data=project_string
      if native_blocks
        data['closure_codec']=ClosureValues::VERSION
        data['closure_contract']=ClosureValues.manifest(class_ids:ClosureValues::CLASS_IDS.to_h{|name,_|[name,@classes.fetch(name).fetch('id')]})
      end
      data
    end
    def project_string
      @object_graph_used=true if @rite.records.any?{|r|(r[:symbols]&STRING_APIS).any? || (r[:symbols].include?('String') && r[:symbols].include?('new'))} && @heap.values.any?{|o|o['kind']=='String'}
      project_array
    end
    def project_array
      @object_graph_used=true if @rite.records.any?{|record|(record[:symbols] & %w[join size length empty? chomp chop reverse to_i to_int ceil floor round truncate succ next pred abs zero? positive? negative? odd? even? to_sym intern]).any?}
      @object_graph_used=true if @heap.values.any?{|v|v['kind']=='Array'} && @rite.records.any?{|r|(r[:symbols] & (ARRAY_EXT_ENUMS+%w[rotate rotate! uniq uniq! fill fetch fetch_values product transpose to_h compact compact! flatten! intersection union difference intersect? append prepend deconstruct assoc rassoc values_at insert slice! to_a entries])).any?}
      project_hash
    end
    def project_hash
      @object_graph_used=true if @heap.values.any?{|object|object['kind']=='Hash'}
      data=project_hash_api
      # Cached insertion hashes survive restoration without replaying callbacks.
      data
    end
    def project_hash_api
      names=%w[dig key == eql? < <= > >= freeze frozen? deconstruct_keys __compact __delete __except __merge size length empty? key? has_key? include? member? value? has_value? keys values to_a to_h to_hash clear dup clone delete shift store default default= default_proc default_proc= replace merge merge! update compact compact! invert rehash values_at fetch fetch_values slice except assoc rassoc each each_pair each_key each_value select reject transform_keys transform_values select! reject! filter filter! delete_if keep_if transform_keys! transform_values! compact!]
      # Request-local Hash APIs need allocation facts even when no Hash was captured.
      # Shared names such as String#empty? alone must not select the Hash profile.
      if (@heap.values.any?{|o|o['kind']=='Hash'} || @rite.records.any?{|r|r[:symbols].include?('Hash') ||
          ((r[:symbols] & %w[fetch fetch_values key? has_key? value? has_value? keys values to_hash store default default= default_proc default_proc= merge merge! update invert rehash each_pair each_key each_value transform_keys transform_values transform_keys! transform_values! deconstruct_keys]).any? &&
           r[:instructions].any?{|i|%w[HASH HASHADD HASHCAT].include?(i[:op])})}) && @rite.records.any?{|r|(r[:symbols] & names).any? || r[:instructions].any?{|i|%w[EQ LT LE GT GE].include?(i[:op])}}
        @object_graph_used=true

      end
      native_blocks=@rite.records.any?{|r|r[:instructions].any?{|i|i[:op]=='SENDB' && names.include?(r[:symbols][i[:args][1]])}}
      closure_class_contract! if native_blocks
      data=project_array_opcodes
      if native_blocks
        data['closure_codec']=ClosureValues::VERSION
        data['closure_contract']=ClosureValues.manifest(class_ids:ClosureValues::CLASS_IDS.to_h{|name,_|[name,@classes.fetch(name).fetch('id')]})
      end
      data
    end
    def project_array_opcodes
      # The collection backend uses graph identities even for a plain App
      # holding only an Array. No unrelated instance is needed to enable it.
      @object_graph_used=true if @methods.keys.any?{|method|%w[Array Object].include?(method.split('#',2).first) && %w[[] []= << push].include?(method.split('#',2).last)}
      @object_graph_used=true if @rite.records.any? do |record|
        record[:instructions].any? do |ins|
          %w[ARYCAT ARYPUSH ARYSPLAT AREF ASET APOST SETIDX].include?(ins[:op]) ||
            (%w[SEND SEND0].include?(ins[:op]) && %w[[]= << push].include?(record[:symbols][ins[:args][1]]))
        end
      end
      project_arithmetic
    end
    def project_arithmetic
      @object_graph_used=true if @methods.keys.any?{|name| %w[Integer String NilClass Symbol].include?(name.split('#',2).first)}
      # Native inspection can be the only request operation on a plain saved
      # String/Array. It still needs the restorable graph codec.
      @object_graph_used=true if @rite.records.any? do |record|
        record[:instructions].any? do |ins|
          %w[SEND SEND0 SSEND SSEND0].include?(ins[:op]) && %w[inspect to_s].include?(record[:symbols][ins[:args][1]])
        end
      end
      project_graph
    end
    def project_graph
      data = project_closures
      @rite.records.each{|record|record[:instructions].each{|ins|intern_symbol(symbol(record,ins[:args][1])) if ins[:op]=='LOADSYM'}}
      need = RequestReferenceFlow.needed?(data['ireps'],data['methods'],data['classes']) || @object_graph_used || @intern_symbols&.any? || data['objects'].any?{|o|o['kind']=='Instance' && (o['id'] != @root_app_id || o['class'] != 'App')}
      unless need
        if @graph_standard_error_reserved && !@closure_classes_registered
          data=data.detached;data.fetch('classes').delete('StandardError')
          data.fetch('classes').fetch('RuntimeError')['project_closures']=data.fetch('classes').fetch('Exception').fetch('id')
        end
        return project_legacy_keys(data)
      end
      staged_ids={}
      live = {}; visit = nil
      edge = ->(v){visit.call(v['ref']) if v.is_a?(Hash) && v.key?('ref')}
      visit = lambda do |id|
        next if live[id]
        value = Marshal.load(Marshal.dump(@heap.fetch(id)))
        if id < 0
          staged_ids[id] ||= begin; result=@next_id;@next_id+=1;result;end
          value['id']=staged_ids[id]
        end
        live[id] = value
        case value['kind']
        when 'Instance','Mutex'
          host_file=@guest_host_files && @guest_host_files[id]
          if host_file && !host_file.closed?
            cleanup_guest_host_files!
            raise Unsupported,'cannot save a reachable live host-native File handle'
          end
          value.fetch('ivars').each_value(&edge)
          if (method=value['method_value'])
            edge.call(method['receiver']);edge.call(method['body'])
          end
        when 'Array' then value.fetch('elements').each(&edge);value.fetch('ivars',{}).each_value(&edge)
        when 'Hash'
          value.fetch('entries').flatten(1).each(&edge); edge.call(value['default']); edge.call(value['default_proc'])
        when 'Cell' then edge.call(value['value'])
        when 'VisibilityScope' then edge.call(value['self'])
        when 'Env'
          raise Unsupported,'cannot save active Env' unless value['closed']
          edge.call(value['parent']); value.fetch('cells').each{|_,v|edge.call(v)}
        when 'Closure'
          edge.call(value['self']); edge.call(value['env']); edge.call(value['return_guard_env']); edge.call(value['visibility_scope']); edge.call(value.fetch('return_home')['env'])
          value['return_home']['state']='inactive'; value['break_home'].delete('scope'); value['break_home']['state']='inactive'
        when 'GuestException'
          raise Unsupported,'cannot save StopIteration result metadata' if value.key?('result')
          %w[message name args backtrace].each{|field|edge.call(value[field])}
        when 'NativeProc'
          supported_hash_lookup=value['method']=='[]' && value['opcode']=='GETIDX' && value['arity']==1
          supported_symbol_send=value['method']=='symbol_send' && value['arity'].nil? && value['receiver'].is_a?(Hash) && value['receiver'].key?('symbol')
          raise Unsupported, 'cannot save transient native callback' unless supported_hash_lookup || supported_symbol_send
          edge.call(value.fetch('receiver'))
        when 'Enumerator'
          raise Unsupported, 'cannot save Enumerator feed metadata' if value.key?('feed')
          raise Unsupported, 'cannot save suspended Ruby Enumerator continuation' if @core_enum_fibers&.key?(id)
          edge.call(value.fetch('receiver'));value.fetch('arguments').each(&edge);edge.call(value['arguments_array'])
          edge.call(value['sequence']);edge.call(value['peek_values'])
        when 'Range' then edge.call(value['begin']);edge.call(value['end']);value.fetch('ivars',{}).each_value(&edge)
        when 'String','Float','ClassRef' then nil
        else raise Unsupported,"unsupported saved object kind #{value['kind']}"
        end
      end
      visit.call(@root_app_id)
      definition_roots.each(&edge) if respond_to?(:definition_roots)
      # No live host IO can be represented in a request snapshot. The walk
      # above rejects reachable handles; now close and discard handles whose
      # guest wrappers are unreachable from the saved app state.
      cleanup_guest_host_files!(live.keys) if respond_to?(:cleanup_guest_host_files!)
      relocate=nil
      relocate=lambda do |value|
        case value
        when Array then value.map{|child|relocate.call(child)}
        when Hash
          return ref(staged_ids.fetch(value['ref'])) if value.keys==['ref'] && value['ref']<0
          value.to_h{|name,child|[name,relocate.call(child)]}
        else value end
      end
      live.transform_values!{|value|relocate.call(value)}
      shapes = []
      live.values.select{|v|v['kind']=='Instance'}.each do |v|
        names = v['ivars'].keys.sort
        shape = shapes.find{|entry|entry['ivars']==names}
        shape ||= {'id'=>shapes.length+1,'ivars'=>names}.tap{|entry|shapes << entry}
        v['shape_id']=shape['id']
      end
      forwarded_block=@rite.records.any? do |record|
        entry=record[:instructions].first
        (entry && entry[:op]=='ENTER' && (entry[:args][0] & 4096)!=0 && (entry[:args][0] & 3)==3) || record[:instructions].any?{|ins|ins[:op]=='SUPER'}
      end
      if data.key?('closure_contract') || live.values.any?{|v|v['kind']=='Closure' || v['method_value']} || forwarded_block
        closure_class_contract!
        data['closure_codec']=ClosureValues::VERSION
        data['closure_contract']=ClosureValues.manifest(class_ids: ClosureValues::CLASS_IDS.to_h{|name,_|[name,@classes.fetch(name).fetch('id')]})
      end
      data['float_value_contract']=ObjectGraph.float_contract if live.values.any?{|v|v['kind']=='Float'}
      data['native_value_contract']=NativeValues.contract if live.values.any?{|v|%w[NativeProc Enumerator].include?(v['kind'])}
      data['mutex_value_contract']=NativeValues.mutex_contract if live.values.any?{|v|v['kind']=='Mutex'}
      data.merge('schema_version'=>ObjectGraph::SCHEMA,'object_graph_codec'=>ObjectGraph::VERSION,
        'object_graph_contract'=>ObjectGraph.contract, 'shapes'=>shapes,
        'symbols'=>(@intern_symbols || {}).map{|name,id|{'id'=>id,'name'=>name}},
        'objects'=>live.values.sort_by{|v|v['id']})
    end
    def project_closures
      request_closures = ClosureValues.request_closure_constructor?(@rite.records, @methods, root_class:@heap.fetch(@root_app_id).fetch('class'),classes:@classes,objects:@heap,root_object:@heap.fetch(@root_app_id))
      return project_base unless @closure_initialization || request_closures
      closure_class_contract!
      live = {}
      visit = nil
      edge = ->(value) { visit.call(value.fetch('ref')) if value.is_a?(Hash) && value.key?('ref') }
      visit = lambda do |id|
        next if live[id]
        original = @heap.fetch(id)
        value = Marshal.load(Marshal.dump(original))
        live[id] = value
        case value['kind']
        when 'Instance' then value.fetch('ivars').each_value(&edge)
        when 'Array' then value.fetch('elements').each(&edge)
        when 'Hash' then value.fetch('entries').flatten(1).each(&edge)
        when 'Cell' then edge.call(value.fetch('value'))
        when 'Env'
          raise Unsupported, 'snapshot contains an active lexical Env' unless value.fetch('closed')
          edge.call(value['parent']); value.fetch('cells').each { |_, cell| edge.call(cell) }
        when 'Closure'
          edge.call(value.fetch('self')); edge.call(value.fetch('env')); edge.call(value['return_guard_env']); edge.call(value['visibility_scope'])
          edge.call(value.fetch('return_home').fetch('env'))
          value['return_home']['state'] = 'inactive'
          value['break_home'].delete('scope'); value['break_home']['state'] = 'inactive'
        when 'GuestException' then %w[message name args backtrace].each{|field|edge.call(value[field])}
        when 'NativeProc' then edge.call(value['receiver'])
        when 'Enumerator'
          edge.call(value['receiver']);value.fetch('arguments').each(&edge);edge.call(value['arguments_array'])
          edge.call(value['sequence']);edge.call(value['peek_values'])
        when 'VisibilityScope' then edge.call(value['self'])
        when 'String','Float','ClassRef' then nil
        else raise Unsupported, "unsupported Closure graph kind #{value['kind']}"
        end
      end
      visit.call(@root_app_id)
      data = project_base
      return data unless request_closures || live.values.any? { |value| value['kind'] == 'Closure' }
      data.merge('schema_version' => ClosureValues::SCHEMA_VERSION,
        'closure_codec' => ClosureValues::VERSION,
        'closure_contract' => ClosureValues.manifest(class_ids: ClosureValues::CLASS_IDS.to_h { |name, _| [name, @classes.fetch(name).fetch('id')] }),
        'objects' => live.values.sort_by { |value| value.fetch('id') })
    end
    def project_base
      raise ArgumentError, 'run initialization first' unless @root_app_id
      # Retain class and method graph, but omit abandoned initialization frames
      # and temporary MethodRef/ClassRef objects not reachable from the app.
      live = {}
      visit = lambda do |id|
        return if live[id]
        value = @heap.fetch(id)
        live[id] = value
        edges = case value['kind']
                when 'Instance' then value.fetch('ivars').values
                when 'Array' then value.fetch('elements')
                when 'Hash' then value.fetch('entries').flatten(1)
                else []
                end
        edges.each { |edge| visit.call(edge.fetch('ref')) if edge.is_a?(Hash) && edge.key?('ref') }
      end
      visit.call(@root_app_id)
      definition_roots.each{|value|visit.call(value['ref']) if value.is_a?(Hash) && value.key?('ref')} if respond_to?(:definition_roots)
      InitializationImage.new({ 'schema_version' => 2, 'abi_version' => 'chiburu-wat-v1',
        'builtin_semantics' => 'sealed-core-v1',
        'value_codec' => 'tagged-i64-v1', 'heap_codec' => 'header32-v1',
        'source_digest' => @source_digest,
        'mrbc_format' => 'RITE0400', 'root_app_id' => @root_app_id,
        'classes' => @classes, 'methods' => @methods,
        'main_object_id' => @main_object.fetch('ref'),
        'objects' => live.values.sort_by { |v| v['id'] },
        'ireps' => @rite.records })
    end
  end
 end
end
