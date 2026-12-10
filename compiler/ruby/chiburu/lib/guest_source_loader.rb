# frozen_string_literal: true
require 'pathname'
require 'rbconfig'
require_relative 'source_loader_plan'
require_relative 'defined_constant_lowering'

module ChiburuPrototype
  # Initialization-time loader for source units captured into one RiteBundle.
  # Calls remain attached to their original IREP/PC and synchronously enter the
  # dependency root, preserving nested callsite order.
  module GuestSourceLoader
    SCANNER_SUPPORTED_METHODS = %w[new string string= eos? pos pos= getch peek scan scan_until []].freeze
    CONSTANT_PATH = /\A(?:::)?[A-Z][A-Za-z0-9_]*(?:::[A-Z][A-Za-z0-9_]*)*\z/
    SCANNER_METADATA_METHODS = %w[class is_a? kind_of? respond_to? respond_to_missing?].freeze

    def configure_source_loader(bundle, plan)
      # Capture slot planning depends on which parent edges are storage-only
      # (the synthetic root) versus lexical source roots.
      @initializer_capture_slots = nil
      @source_loader_roots = bundle.source_roots.transform_keys { |path| File.expand_path(path) }
      @source_loader_initialization_features = Array(plan['initialization_features']).map do |item|
        {'feature'=>item.fetch('feature'), 'path'=>File.expand_path(item.fetch('path'))}
      end
      @source_loader_entry = bundle.entry_root
      @source_loader_record_paths = bundle.record_sources.transform_values { |path| File.expand_path(path) }
      @source_loader_load_path = Array(plan['load_path']).map { |path| File.expand_path(path) }
      @source_loader_plan_core_apis = Array(plan['core_apis'])
      @source_loader_call_sites = {}
      @source_loader_regexp_literal_sites = {}
      @source_loader_states = {}
      @source_loader_events = []
      @source_autoloads = {}
      @source_loader_host_scanners = {}
      @source_loader_host_scanner_next = 1
      source_loader_register_call_sites(@rite.records, plan['callsites'], @source_loader_record_paths)
      self
    end

    # A restored snapshot must retain the validated `defined?` query map.
    # Rehydrating the capture loader itself would also re-enable require,
    # autoload, host initialization bridges, and environment interception.
    def restore_defined_query_sites(source_loader)
      return self unless source_loader
      sites = source_loader['query_sites']
      records = source_loader['record_paths']
      plan = source_loader['plan']
      plan_callsites = plan.is_a?(Hash) ? plan['callsites'] : nil
      unless source_loader['version'] == 'callsite-loader-v1' && sites.is_a?(Array) && records.is_a?(Hash) && plan_callsites.is_a?(Array)
        raise Unsupported, 'saved graph defined? query metadata is missing or invalid'
      end
      unless records.all? { |id, path| id.is_a?(String) && id.match?(/\A(?:0|[1-9][0-9]*)\z/) && path.is_a?(String) } &&
          records.keys.map(&:to_i).uniq.length == records.length
        raise Unsupported, 'saved graph defined? record paths are invalid'
      end

      registered = {}
      is_runtime_site = ->(row) { row.is_a?(Hash) && (row['kind'].to_s.start_with?('defined_') || row['kind'] == 'regexp_literal') }
      expected = plan_callsites.select(&is_runtime_site)
      query_rows = sites.select(&is_runtime_site)
      unless query_rows.length >= expected.length && expected.all? do |candidate|
        query_rows.any? { |row| row.reject { |name, _| %w[irep pc].include?(name) } == candidate }
      end
        raise Unsupported, 'saved graph defined? query metadata is incomplete'
      end
      query_rows.each do |row|
        unless row.is_a?(Hash) && row['irep'].is_a?(Integer) && row['irep'] >= 0 && row['pc'].is_a?(Integer) && row['pc'] >= 0 &&
            (row['kind'].to_s.start_with?('defined_') || row['kind'] == 'regexp_literal') && row['synthetic_name'].is_a?(String) &&
            row['token'].is_a?(String) && row['token'].match?(row['kind'] == 'regexp_literal' ? /\A[0-9a-f]{16}\z/ : /\A[0-9a-f]{12}\z/)
          raise Unsupported, 'saved graph runtime query metadata is malformed'
        end
        prefix = {
          'defined_constant'=>DefinedConstantLowering::API_PREFIX,
          'defined_class_variable'=>DefinedConstantLowering::CLASS_VARIABLE_API_PREFIX,
          'defined_instance_variable'=>DefinedConstantLowering::INSTANCE_VARIABLE_API_PREFIX,
          'defined_constant_path'=>DefinedConstantLowering::CONSTANT_PATH_API_PREFIX,
          'defined_method_call'=>DefinedConstantLowering::METHOD_API_PREFIX,
          'defined_forwarding_super'=>DefinedConstantLowering::SUPER_API_PREFIX,
          'regexp_literal'=>RegexpLiteralLowering::API_PREFIX
        }[row['kind']]
        unless prefix && row['synthetic_name'] == "#{prefix}#{row['token']}__"
          raise Unsupported, 'saved graph runtime query kind and selector mismatch'
        end
        key = [row['irep'], row['pc']]
        record = @rite.records[key.first]
        ins = record && record[:instructions].find { |candidate| candidate[:pc] == key.last }
        allowed_op = ins && %w[SSEND SSEND0 SEND SEND0 SENDB SSENDB].include?(ins[:op])
        selector = allowed_op && record[:symbols][ins[:args][1]]
        unless record && record[:id] == row['irep'] && row['source_path'].is_a?(String) &&
            records.fetch(row['irep'].to_s, nil) == row['source_path'] &&
            selector == row['synthetic_name'] && row['synthetic_name'].end_with?(row['token'] + '__')
          raise Unsupported, 'saved graph runtime query metadata does not match RITE'
        end
        call = AppKeywordEntry.decode_call(%w[SSEND0 SEND0].include?(ins[:op]) ? 0 : ins[:args][2])
        expected_arity = case row['kind']
                         when 'defined_constant', 'defined_class_variable', 'defined_instance_variable', 'defined_constant_path' then 2
                         when 'defined_method_call' then row['receiver_kind'] == 'self' ? 4 : 3
                         when 'defined_forwarding_super' then 1
                         when 'regexp_literal' then 3
                         end
        unless expected_arity && !call[:packed_positional] && call[:positional_count] == expected_arity && call[:keyword_count].zero? && !call[:packed_keywords]
          raise Unsupported, 'saved graph runtime query argument layout mismatch'
        end
        raise Unsupported, 'duplicate saved graph defined? query site' if registered.key?(key)
        registered[key] = row
      end
      @source_loader_record_paths = records.transform_keys(&:to_i)
      @source_loader_call_sites = registered
      @source_loader_events = []
      self
    end

    def source_loader_register_call_sites(records, callsites, paths)
      callsites=Array(callsites)
      rows = callsites.group_by { |row| [File.expand_path(row['source_path']), row['line'], row['kind']] }
      rows.each_value { |items| items.sort_by! { |item| item['start_offset'] } }
      synthetic_rows = callsites.select { |row| row['synthetic_name'] }.group_by { |row| [File.expand_path(row['source_path']), row['synthetic_name']] }
      row_indices = Hash.new(0)
      records.each do |record|
        path = paths[record[:id]]
        next unless path
        record[:instructions].each do |ins|
          next unless %w[SSEND SSEND0 SEND SEND0 SENDB SSENDB].include?(ins[:op])
          selector = record[:symbols][ins[:args][1]]
          kind = selector if %w[require require_relative load autoload].include?(selector)
          kind = 'defined_constant' if selector.start_with?(DefinedConstantLowering::API_PREFIX)
          kind = 'defined_class_variable' if selector.start_with?(DefinedConstantLowering::CLASS_VARIABLE_API_PREFIX)
          kind = 'defined_instance_variable' if selector.start_with?(DefinedConstantLowering::INSTANCE_VARIABLE_API_PREFIX)
          kind = 'defined_constant_path' if selector.start_with?(DefinedConstantLowering::CONSTANT_PATH_API_PREFIX)
          kind = 'defined_method_call' if selector.start_with?(DefinedConstantLowering::METHOD_API_PREFIX)
          kind = 'defined_forwarding_super' if selector.start_with?(DefinedConstantLowering::SUPER_API_PREFIX)
          kind = 'regexp_literal' if selector.start_with?(RegexpLiteralLowering::API_PREFIX)
          next unless kind
          next if %w[SENDB SSENDB].include?(ins[:op]) && kind != 'defined_method_call'
          line = source_loader_line(record, ins[:pc], path)
          row_key = [File.expand_path(path), line, kind]
          options = rows.fetch(row_key, [])
          callsite = if %w[defined_constant defined_class_variable defined_instance_variable defined_constant_path defined_method_call defined_forwarding_super regexp_literal].include?(kind)
                       synthetic_rows.fetch([File.expand_path(path), selector], []).first
                     else
                       options[row_indices[[record[:id], *row_key]]]
                     end
          row_indices[[record[:id], *row_key]] += 1 if callsite && !%w[defined_constant defined_class_variable defined_instance_variable defined_constant_path defined_method_call defined_forwarding_super regexp_literal].include?(kind)
          @source_loader_call_sites[[record[:id], ins[:pc]]] = callsite if callsite
          @source_loader_regexp_literal_sites[[record[:id],ins[:pc]]] = callsite if callsite && kind=='regexp_literal'
        end
      end
    end

    # Explicitly selected declarations may be initialized after the Rack app
    # registers. Other autoloads keep their normal lazy state.
    def preload_constants(paths)
      unless paths.is_a?(Array) && paths.all? { |path| path.is_a?(String) && CONSTANT_PATH.match?(path) }
        raise ArgumentError, "capture.preload_constants expects an array of constant paths"
      end
      paths.uniq.each do |path|
        owner = 'Object'
        names = path.delete_prefix('::').split('::')
        names.each_with_index do |name, index|
          found, value = definition_constant_lookup(owner, name, false)
          raise Unsupported, "preloaded constant is missing: #{path}" unless found
          next if index + 1 == names.length
          object = core_object(value)
          raise Unsupported, "invalid namespace in preloaded constant: #{path}" unless object && object['kind'] == 'ClassRef'
          owner = object.fetch('name')
        end
      end
    end

    def run_initialization
      return super unless @source_loader_entry
      @source_loader_initialization_features.each do |item|
        path = item.fetch('path')
        root = @source_loader_roots[path]
        raise Unsupported, "guest bootstrap source missing from bundle: #{path}" unless root
        state = @source_loader_states[path]
        if state == :loading || state == :loaded
          @source_loader_events << {
            'kind'=>'bootstrap_require', 'feature'=>item.fetch('feature'), 'path'=>path,
            'result'=>false, 'state'=>state.to_s, 'scope'=>'capture initialization only'
          }
          next
        end
        @source_loader_states[path] = :loading
        event = {
          'kind'=>'bootstrap_require', 'feature'=>item.fetch('feature'), 'path'=>path,
          'result'=>nil, 'state'=>'loading', 'scope'=>'capture initialization only'
        }
        @source_loader_events << event
        begin
          execute(root, @main_object, [])
          @source_loader_states[path] = :loaded
          event['result'] = true
          event['state'] = 'loaded'
        rescue Exception
          @source_loader_states.delete(path)
          event['result'] = 'error'
          event['state'] = 'failed'
          raise
        end
      end
      execute(@source_loader_entry, @main_object, [])
      raise Unsupported, 'Chiburu.run(app) was not reached' unless @root_app_id
      self
    rescue Captured
      self
    rescue Exception
      cleanup_guest_host_files! if respond_to?(:cleanup_guest_host_files!)
      raise
    end

    def dispatch(receiver, name, args, record, ins, **kwargs, &block)
      if (active=(@initializer_frames || []).last)
        active[:selector]=name.to_s
      end
      object = core_object(receiver)
      file_owner=object && object['kind']=='ClassRef' ? object['name'] : core_class(receiver)
      if @source_loader_roots && object && %w[File IO].include?(file_owner) &&
          @classes.dig(file_owner, 'file_constants_core') == 'path-separators-v1'
        # Class/IO metadata remains usable; filesystem behavior does not.
        metadata_api=%w[
          class name superclass ancestors const_defined? const_get constants to_s inspect is_a? kind_of? respond_to?
        ]
        lookup_owner=object['kind']=='ClassRef' ? (@classes.dig(file_owner,'singleton_class') || 'Class') : file_owner
        selected=lookup_instance_method(lookup_owner,name)
        selected_owner,_visibility=source_loader_method_owner(lookup_owner,name)
        selected_owner ||= method_value_native_owner(receiver,name,owner:lookup_owner) if respond_to?(:method_value_native_owner, true)
        file_specific_owners=[file_owner,'IO',@classes.dig('File','singleton_class'),@classes.dig('IO','singleton_class')]
        inherited_core_api=selected_owner && !file_specific_owners.include?(selected_owner)
        # A deliberately small host-native bridge used during initialization
        # (notably Logger's CRuby log-device probe). All other filesystem APIs
        # remain rejected by this guard.
        host_file_api=(object['kind']=='ClassRef' && file_owner=='File' && %w[open new].include?(name)) ||
          (object['kind']=='Instance' && file_owner=='File' && %w[fileno path closed? close].include?(name))
        reflective_owner=object['kind']=='ClassRef' && definition_ancestors(lookup_owner).find do |ancestor|
          GuestReflection::REFLECTION_NATIVE_METHODS.fetch(ancestor,[]).include?(name)
        end
        if !metadata_api.include?(name) && !host_file_api && !selected && !inherited_core_api && !reflective_owner && !@method_native_aliases.key?("#{lookup_owner}##{name}")
          unsupported(record,ins,"filesystem operation is not implemented for #{file_owner}##{name}")
        end
      end
      if object && object['kind'] == 'ClassRef' && @classes.dig(object['name'], 'socket_core') == 'ipaddr-constants-v1'
        unless %w[const_defined? const_get constants name superclass ancestors class to_s inspect is_a? kind_of?].include?(name)
          unsupported(record, ins, "Socket operation is not implemented by the IPAddr constants core: #{name}")
        end
      end
      if @source_loader_roots && object && object['kind'] == 'ClassRef' && @classes.dig(object['name'], 'date_core') == 'bootstrap-only-v1'
        date_owner = object['name']
        date_singleton = @classes.dig(date_owner, 'singleton_class')
        date_method = date_singleton && lookup_instance_method(date_singleton, name)
        date_native = @method_native_aliases.key?("#{date_singleton}##{name}")
        metadata_api = %w[const_defined? const_get constants name superclass ancestors class to_s inspect is_a? kind_of? respond_to?]
        unless metadata_api.include?(name) || date_method || date_native
          unsupported(record, ins, "Date API is not implemented by the bootstrap-only date_core adapter: #{name}")
        end
      end
      if @source_loader_roots && object && object['kind'] == 'HostStringScanner'
        singleton = object['singleton_class']
        return super(receiver, name, args, record, ins, **kwargs, &block) if SCANNER_METADATA_METHODS.include?(name) || lookup_instance_method('StringScanner', name) || @method_native_aliases.key?("StringScanner##{name}") || (singleton && lookup_instance_method(singleton, name))
        return source_loader_scanner_dispatch(receiver, name, args, record, ins, kwargs, block)
      end
      if @source_loader_roots && object && object['kind'] == 'ClassRef' && object['name'] == 'StringScanner' && name == 'new' && source_scanner_new_selected?(object)
        return source_loader_scanner_new(args, record, ins, kwargs, block)
      end
      call = @source_loader_call_sites && @source_loader_call_sites[[record[:id], ins[:pc]]]
      if call
        if call['kind'] == 'defined_constant'
          return source_loader_defined_constant(receiver, name, args, call, record, ins, kwargs, block)
        elsif call['kind'] == 'defined_class_variable'
          return source_loader_defined_class_variable(receiver, name, args, call, record, ins, kwargs, block)
        elsif call['kind'] == 'defined_instance_variable'
          return source_loader_defined_instance_variable(receiver, name, args, call, record, ins, kwargs, block)
        elsif call['kind'] == 'defined_constant_path'
          return source_loader_defined_constant_path(receiver, name, args, call, record, ins, kwargs, block)
        elsif call['kind'] == 'defined_method_call'
          return source_loader_defined_method_call(receiver, name, args, call, record, ins, kwargs, block)
        elsif call['kind'] == 'defined_forwarding_super'
          return source_loader_defined_forwarding_super(receiver, name, args, call, record, ins, kwargs, block)
        elsif call['kind'] == 'regexp_literal'
          return source_loader_regexp_literal(receiver,name,args,call,record,ins,kwargs,block)
        end
        return super(receiver, name, args, record, ins, **kwargs, &block) unless source_loader_builtin_selected?(receiver, name, call)
        return source_loader_dispatch(receiver, name, args, call, record, ins, kwargs, block)
      end
      super(receiver, name, args, record, ins, **kwargs, &block)
    end

    def source_loader_regexp_literal(receiver,name,args,call,record,ins,kwargs,block)
      valid=name==call['synthetic_name'] && name.start_with?(RegexpLiteralLowering::API_PREFIX) &&
        args.length==3 && !block && kwargs.fetch(:block,nil).nil? && kwargs.fetch(:keywords,[]).empty? &&
        source_loader_string(args[2])==call['token'] && args[1]==call['options'] &&
        core_object(args[0])&.[]('kind')=='String'
      unsupported(record,ins,"Regexp encoded literal internal callsite mismatch: #{[name,call,args,block,kwargs].inspect}") unless valid
      pattern=core_object(args[0])
      options=call.fetch('options')
      begin
        Regexp.new(string_core_host(args[0]),options)
      rescue RegexpError, Encoding::CompatibilityError => error
        core_error('RegexpError',error.message)
      end
      source=allocate('String',pattern.reject{|key,_|%w[id kind singleton_class].include?(key)}.merge('frozen'=>true))
      allocate('Instance','class'=>'Regexp','ivars'=>{'@source'=>source,'@options'=>options})
    end

    def captured_guest_constant(record, ins, name)
      # Mirror GuestCoreDefinitions' lexical search order. Fire an Object
      # autoload only after inner lexical owners have had a chance to provide
      # the same constant; otherwise a shadowed autoload would run too early.
      lexical_owner = definition_variable_owner
      singleton_owner = @classes.dig(lexical_owner, 'singleton_class')
      nesting = @record_nesting.fetch(@execution_ids.last, [])
      lexical_paths = []
      current = lexical_owner
      while current && !current.empty?
        lexical_paths << current
        current = current.rpartition('::').first
        current = nil if current.empty?
      end
      owners = (nesting + [definition_owner, lexical_owner, singleton_owner] + lexical_paths).compact.uniq
      owners = owners.flat_map { |owner| definition_ancestors(owner) }.uniq
      owners.each do |owner|
        return super if @classes[owner].fetch('constants', {}).key?(name)
        source_autoload_fire(owner, name, record, ins)
        return super if @classes[owner].fetch('constants', {}).key?(name)
      end
      return super if @classes.dig('Object', 'constants')&.key?(name)
      source_autoload_fire('Object', name, record, ins)
      super
    end

    def definition_constant_declared?(owner, name)
      return true if super
      entry = @source_autoloads&.fetch([owner, name], nil)
      entry && entry['state'] == 'pending' && !@source_loader_states[entry['path']]
    end

    def definition_constant_lookup(owner, name, inherit = true)
      chain = inherit ? definition_ancestors(owner) : [owner]
      chain.each do |candidate|
        return [true, @classes[candidate].fetch('constants', {}).fetch(name)] if @classes[candidate].fetch('constants', {}).key?(name)
        source_autoload_fire(candidate, name, @rite.records[@execution_ids&.last || 0], nil)
        return [true, @classes[candidate].fetch('constants', {}).fetch(name)] if @classes[candidate].fetch('constants', {}).key?(name)
      end
      super
    end

    def snapshot
      data = super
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

    private

    def source_loader_defined_constant(receiver, name, args, call, record, ins, kwargs, block)
      unsupported(record, ins, 'defined? internal constant API callsite mismatch') unless
        name == call['synthetic_name'] && name.start_with?(DefinedConstantLowering::API_PREFIX) &&
        args.length == 2 && source_loader_string(args[0]) == call['constant'] && source_loader_string(args[1]) == call['token'] && !block &&
        (kwargs.fetch(:keywords, []).nil? || kwargs.fetch(:keywords, []).empty?)
      # Guest String snapshots currently expose only the VM's binary byte
      # encoding marker; guest string operations use its UTF-8 profile.
      result = source_defined_constant?(record, call['constant'])
      @source_loader_events << {
        'kind'=>'defined_constant_query', 'constant'=>call['constant'], 'result'=>result,
        'caller'=>@source_loader_record_paths[record[:id]], 'pc'=>ins[:pc]
      }
      result ? allocate('String', 'bytes'=>'constant'.unpack1('H*'), 'encoding'=>'binary', 'string_mode'=>'us_ascii') : nil
    end

    def source_loader_defined_class_variable(receiver, name, args, call, record, ins, kwargs, block)
      variable = call['class_variable']
      valid = name == call['synthetic_name'] && name.start_with?(DefinedConstantLowering::CLASS_VARIABLE_API_PREFIX) &&
        args.length == 2 && source_loader_string(args[0]) == variable && source_loader_string(args[1]) == call['token'] &&
        variable.is_a?(String) && /\A@@(?:\p{Alpha}|_)\p{Word}*\z/u.match?(variable) && !block &&
        (kwargs.fetch(:keywords, []).nil? || kwargs.fetch(:keywords, []).empty?)
      unsupported(record, ins, "defined? internal class-variable API callsite mismatch: #{[name, call, args.map { |value| source_loader_string(value) }, !!block, kwargs].inspect}") unless valid
      result = source_defined_class_variable?(variable)
      @source_loader_events << {
        'kind'=>'defined_class_variable_query', 'class_variable'=>variable, 'result'=>result,
        'caller'=>@source_loader_record_paths[record[:id]], 'pc'=>ins[:pc]
      }
      return nil unless result
      allocate('String', 'bytes'=>'class variable'.unpack1('H*'), 'encoding'=>'binary', 'string_mode'=>'us_ascii')
    end

    def source_defined_class_variable?(name)
      owner = definition_variable_owner
      definition_ancestors(owner).any? do |candidate|
        @classes.dig(candidate, 'class_variables')&.key?(name)
      end
    end

    def source_loader_defined_constant_path(receiver, name, args, call, record, ins, kwargs, block)
      path = call['constant_path']
      segments = call['segments']
      absolute = call['absolute']
      unsupported(record, ins, 'defined? internal constant-path API callsite mismatch') unless
        name == call['synthetic_name'] && name.start_with?(DefinedConstantLowering::CONSTANT_PATH_API_PREFIX) &&
        args.length == 2 && source_loader_string(args[0]) == path && source_loader_string(args[1]) == call['token'] &&
        segments.is_a?(Array) && !segments.empty? && segments.all? { |segment| segment.is_a?(String) && !segment.empty? } &&
        path == (absolute ? '::' : '') + segments.join('::') &&
        [true, false].include?(absolute) && !block && (kwargs.fetch(:keywords, []).nil? || kwargs.fetch(:keywords, []).empty?)
      result = source_defined_constant_path?(record, segments, absolute, ins)
      @source_loader_events << {
        'kind'=>'defined_constant_path_query', 'constant_path'=>path, 'segments'=>segments,
        'absolute'=>absolute, 'result'=>result, 'caller'=>@source_loader_record_paths[record[:id]], 'pc'=>ins[:pc]
      }
      return nil unless result
      allocate('String', 'bytes'=>'constant'.unpack1('H*'), 'encoding'=>'binary', 'string_mode'=>'us_ascii')
    end

    def source_defined_constant_path?(record, segments, absolute, ins)
      owners = absolute ? source_qualified_constant_owners('Object') : source_defined_constant_owners(record)
      value = nil
      segments.each_with_index do |segment, index|
        final = index == segments.length - 1
        found, value = source_constant_path_lookup(owners, segment, record, ins, fire_autoload: !final)
        return false unless found
        return true if final
        object = core_object(value)
        return false unless object && object['kind'] == 'ClassRef'
        owner = object['name']
        return false unless @classes.key?(owner)
        # Qualified constant lookup searches the namespace and its explicit
        # ancestors, but Ruby's `C::X` does not fall back into Object::X.
        owners = source_qualified_constant_owners(owner)
      end
      false
    end

    def source_loader_defined_method_call(receiver, name, args, call, record, ins, kwargs, block)
      block ||= kwargs[:block]
      selector = call['method']
      receiver_kind = call['receiver_kind']
      valid = name == call['synthetic_name'] && name.start_with?(DefinedConstantLowering::METHOD_API_PREFIX) &&
        args.length == (receiver_kind == 'self' ? 4 : 3) && source_loader_string(args[0]) == selector &&
        source_loader_string(args[1]) == call['token'] && source_loader_string(args[2]) == receiver_kind &&
        %w[implicit self local constant constant_path].include?(receiver_kind) &&
        (kwargs.fetch(:keywords, []).nil? || kwargs.fetch(:keywords, []).empty?)
      valid &&= !block if receiver_kind != 'local'
      valid &&= args[3] == receiver if receiver_kind == 'self'
      valid &&= block if receiver_kind == 'local'
      valid &&= !block && call['constant_segments'].is_a?(Array) && !call['constant_segments'].empty? &&
        call['constant_segments'].all? { |segment| segment.is_a?(String) && !segment.empty? } &&
        [true, false].include?(call['absolute']) if %w[constant constant_path].include?(receiver_kind)
      unsupported(record, ins, 'defined? internal method-call API callsite mismatch') unless valid

      result = if receiver_kind == 'implicit'
                 source_loader_method_respond_to?(receiver, selector, true, record, ins)
               else
                 begin
                   found, target = source_loader_defined_method_receiver(receiver_kind, args, call, block, record, ins)
                   found && source_loader_explicit_method?(target, selector, record, ins)
                 rescue GuestVM::GuestRaised
                   false
                 end
               end
      @source_loader_events << {
        'kind'=>'defined_method_query', 'method'=>selector, 'receiver_kind'=>receiver_kind,
        'result'=>!!result, 'caller'=>@source_loader_record_paths[record[:id]], 'pc'=>ins[:pc]
      }
      return nil unless result
      allocate('String', 'bytes'=>'method'.unpack1('H*'), 'encoding'=>'binary', 'string_mode'=>'us_ascii')
    end

    def source_loader_defined_method_receiver(receiver_kind, args, call, block, record, ins)
      case receiver_kind
      when 'self'
        [true, args[3]]
      when 'local'
        closure = obj(block)
        [true, execute(closure.fetch('irep'), closure.fetch('self'), [], closure: block)]
      when 'constant'
        source_loader_resolve_constant_receiver(record, call.fetch('constant_segments'), false, ins)
      when 'constant_path'
        source_loader_resolve_constant_receiver(record, call.fetch('constant_segments'), call.fetch('absolute'), ins)
      else
        [false, nil]
      end
    end

    def source_loader_defined_forwarding_super(receiver, name, args, call, record, ins, kwargs, block)
      valid = name == call['synthetic_name'] && name.start_with?(DefinedConstantLowering::SUPER_API_PREFIX) &&
        args.length == 1 && source_loader_string(args[0]) == call['token'] &&
        kwargs.fetch(:keywords, []).to_a.empty? && !block
      unsupported(record, ins, 'defined? forwarding-super internal callsite mismatch') unless valid

      found = false
      if call['method_scope']
        entries = @execution_method_entries || []
        names = @execution_method_names || []
        if entries.empty? || names.empty?
          unsupported(record, ins, 'defined?(super) reached without its active method context')
        end
        lexical = @execution_closures&.last
        lexical_object = lexical && lexical.is_a?(Hash) && lexical.key?('ref') ? obj(lexical) : nil
        lexical_entry = lexical_object && lexical_object['defined_super_method_entry']
        if lexical_entry
          method_index = entries.rindex(lexical_entry)
          unsupported(record, ins, 'defined?(super) block was called without its defining method context') unless method_index
          selected_owner = lexical_entry.split('#', 2).first
          selector = lexical_object['defined_super_method_name']
        else
          method_index = entries.length - 1
          selected_owner = entries[method_index].split('#', 2).first
          selector = names[method_index]
        end
        unsupported(record, ins, 'defined?(super) lexical method selector is unavailable') unless selector.is_a?(String)
        actual_receiver = @execution_receivers&.last
        unless actual_receiver
          unsupported(record, ins, 'defined?(super) active receiver is unavailable')
        end
        actual_owner = source_loader_method_lookup_owner(actual_receiver)
        ancestors = definition_ancestors(actual_owner)
        selected_index = ancestors.index(selected_owner)
        unsupported(record, ins, "defined?(super) method owner #{selected_owner.inspect} is absent from receiver #{actual_owner.inspect} ancestors #{ancestors.inspect}") unless selected_index
        ancestors.drop(selected_index + 1).each do |owner|
          entry = @classes[owner]
          next unless entry
          # An undef entry terminates super lookup even if a more distant
          # ancestor has a method with the same selector.
          break if entry.fetch('undefined_methods', []).include?(selector)
          next if entry.fetch('removed_native_methods', []).include?(selector)
          if @methods.key?(owner + '#' + selector) || @method_native_aliases.key?(owner + '#' + selector) || native_method_defined_at?(owner, selector)
            found = true
            break
          end
        end
      end
      @source_loader_events << {
        'kind'=>'defined_forwarding_super_query', 'result'=>found ? 'super' : nil,
        'caller'=>@source_loader_record_paths[record[:id]], 'pc'=>ins[:pc]
      }
      return nil unless found
      allocate('String', 'bytes'=>'super'.unpack1('H*'), 'encoding'=>'binary', 'string_mode'=>'us_ascii')
    end

    def source_loader_resolve_constant_receiver(record, segments, absolute, ins)
      owners = absolute ? source_qualified_constant_owners('Object') : source_defined_constant_owners(record)
      value = nil
      segments.each_with_index do |segment, index|
        found, value = source_constant_path_lookup(owners, segment, record, ins, fire_autoload: true)
        return [false, nil] unless found
        next if index == segments.length - 1
        object = core_object(value)
        return [false, nil] unless object && object['kind'] == 'ClassRef' && @classes.key?(object['name'])
        owners = source_qualified_constant_owners(object['name'])
      end
      [true, value]
    end

    def source_loader_method_respond_to?(receiver, selector, include_private, record, ins)
      value = source_loader_dispatch_without_callsite(receiver, 'respond_to?', [intern_symbol(selector), include_private], record, ins)
      core_truth(value)
    end

    def source_loader_dispatch_without_callsite(receiver, selector, args, record, ins)
      key = [record[:id], ins[:pc]]
      callsite = @source_loader_call_sites.delete(key)
      begin
        dispatch(receiver, selector, args, record, ins)
      ensure
        @source_loader_call_sites[key] = callsite if callsite
      end
    end

    def source_loader_explicit_method?(receiver, selector, record, ins)
      owner = source_loader_method_lookup_owner(receiver)
      found_owner, visibility = source_loader_method_owner(owner, selector)
      if found_owner
        return true if visibility == 'public'
        return source_loader_protected_allowed?(receiver, found_owner) if visibility == 'protected'
        return false
      end

      # Mirror defined?'s dynamic-method protocol: ask whether this receiver
      # advertises respond_to_missing?, then call that hook directly. Never
      # call the target or method_missing for an existence query.
      advertised = source_loader_method_respond_to?(receiver, 'respond_to_missing?', true, record, ins)
      return false unless advertised
      hook_owner, = source_loader_method_owner(owner, 'respond_to_missing?')
      return false unless hook_owner
      core_truth(definition_invoke_hook(hook_owner, 'respond_to_missing?', receiver, [intern_symbol(selector), false]))
    end

    def source_loader_method_lookup_owner(receiver)
      object = core_object(receiver)
      singleton = object && object['singleton_class']
      if object && object['kind'] == 'ClassRef'
        singleton ||= @classes.dig(object['name'], 'singleton_class')
        parent_id = @classes.dig(object['name'], 'super')
        while !singleton && parent_id
          ancestor = @classes.find { |_class_name, entry| entry['id'] == parent_id }&.first
          break unless ancestor
          singleton = @classes.dig(ancestor, 'singleton_class')
          break if singleton
          parent_id = @classes.dig(ancestor, 'super')
        end
      end
      singleton || (object && object['kind'] == 'ClassRef' ? 'Class' : core_class(receiver))
    end

    def source_loader_method_owner(owner, selector)
      definition_ancestors(owner).each do |ancestor|
        entry = @classes.fetch(ancestor)
        break if entry.fetch('undefined_methods', []).include?(selector)
        key = "#{ancestor}##{selector}"
        if @methods.key?(key) || @method_native_aliases.key?(key) || native_method_defined_at?(ancestor, selector)
          visibility = @method_visibility[key]
          visibility ||= source_loader_native_method_visibility(ancestor, selector, @method_native_aliases[key])
          return [ancestor, visibility || 'public']
        end
        # A local native remove_method does not hide an ancestor's method.
      end
      [nil, nil]
    end

    def source_loader_native_method_visibility(owner, selector, alias_entry)
      owner = alias_entry['owner'] if alias_entry
      selector = alias_entry['name'] if alias_entry
      return nil unless owner && Object.const_defined?(owner, false)
      host_owner = Object.const_get(owner, false)
      method = selector.to_sym
      return 'private' if host_owner.private_method_defined?(method)
      return 'protected' if host_owner.protected_method_defined?(method)
      'public' if host_owner.public_method_defined?(method)
    rescue NameError, TypeError
      nil
    end

    def source_loader_protected_allowed?(receiver, owner)
      frame = @visibility_frames&.last
      return false unless frame
      caller = frame['self']
      caller_owner = source_loader_method_lookup_owner(caller)
      receiver_owner = source_loader_method_lookup_owner(receiver)
      definition_ancestors(caller_owner).include?(owner) &&
        definition_ancestors(receiver_owner).include?(owner)
    end

    def source_defined_constant_owners(record)
      lexical_owner = definition_variable_owner
      singleton_owner = @classes.dig(lexical_owner, 'singleton_class')
      nesting = @record_nesting.fetch(record[:id], [])
      lexical = (nesting + [definition_owner, lexical_owner, singleton_owner]).compact.uniq
      innermost = lexical.first || 'Object'
      # Bare constant lookup searches lexical owners first, then the
      # innermost lexical owner's full ancestor chain (including Object when
      # Ruby includes it). Qualified `A::B` lookup has different fallback
      # rules and deliberately uses source_qualified_constant_owners.
      owner_ancestors = ([innermost] + definition_ancestors(innermost)).uniq
      ancestors = owner_ancestors.reject { |owner| lexical.include?(owner) }
      object_fallback = if innermost == 'Object' || owner_ancestors.include?('Object') || @classes.dig(innermost, 'module')
                          source_qualified_constant_owners('Object')
                        else
                          []
                        end
      (lexical + ancestors + object_fallback).uniq
    end

    def source_qualified_constant_owners(owner)
      chain = ([owner] + definition_ancestors(owner)).uniq
      chain.reject { |candidate| candidate == 'Object' && owner != 'Object' }
    end

    def source_constant_path_lookup(owners, name, record, ins, fire_autoload:)
      owners.each do |owner|
        constants = @classes.dig(owner, 'constants') || {}
        return [true, constants[name]] if constants.key?(name)
        return [true, @scalar_constants[name]] if owner == 'Object' && @scalar_constants.key?(name)
        autoload = @source_autoloads[[owner, name]]
        return [true, nil] if autoload && autoload['state'] == 'pending' && !fire_autoload
        if autoload && autoload['state'] == 'pending' && fire_autoload
          begin
            source_autoload_fire(owner, name, record, ins)
          rescue GuestVM::GuestRaised
            # CRuby's defined? suppresses a guest exception while resolving an
            # intermediate path. Keep preceding side effects and let a later
            # query retry the still-pending autoload.
            return [false, nil]
          end
          constants = @classes.dig(owner, 'constants') || {}
          return [true, constants[name]] if constants.key?(name)
          return [true, @scalar_constants[name]] if owner == 'Object' && @scalar_constants.key?(name)
        end
      end
      [false, nil]
    end

    def source_loader_defined_instance_variable(receiver, name, args, call, record, ins, kwargs, block)
      variable = call['instance_variable']
      unsupported(record, ins, 'defined? internal instance-variable API callsite mismatch') unless
        name == call['synthetic_name'] && name.start_with?(DefinedConstantLowering::INSTANCE_VARIABLE_API_PREFIX) &&
        args.length == 2 && source_loader_string(args[0]) == variable && source_loader_string(args[1]) == call['token'] &&
        variable.is_a?(String) && /\A@(?:\p{Alpha}|_)\p{Word}*\z/u.match?(variable) && !block &&
        (kwargs.fetch(:keywords, []).nil? || kwargs.fetch(:keywords, []).empty?)
      value = core_object(receiver)
      ivars = if value && value['kind'] == 'ClassRef'
                @classes.dig(value['name'], 'ivars')
              else
                value && value['ivars']
              end
      result = !!(ivars && ivars.key?(variable))
      @source_loader_events << {
        'kind'=>'defined_instance_variable_query', 'instance_variable'=>variable, 'result'=>result,
        'caller'=>@source_loader_record_paths[record[:id]], 'pc'=>ins[:pc]
      }
      return nil unless result
      allocate('String', 'bytes'=>'instance-variable'.unpack1('H*'), 'encoding'=>'binary', 'string_mode'=>'us_ascii')
    end

    def source_defined_constant?(record, name)
      owners = source_defined_constant_owners(record)
      found, = source_constant_path_lookup(owners, name, record, nil, fire_autoload: false)
      found
    end

    def source_loader_line(record, pc, path)
      maps = Array(record[:debug_source_maps]).select do |row|
        file = row['file'] || row[:file]
        file && File.expand_path(file) == path
      end
      points = maps.flat_map { |row| row['points'] || row[:points] }
      points.select { |offset, _line| offset <= pc }.max_by(&:first)&.last
    end

    def source_loader_builtin_selected?(receiver, name, call)
      return false if call['explicit_receiver'] && name != 'autoload'
      value = core_object(receiver)
      if name == 'autoload' && value && value['kind'] == 'ClassRef'
        owner = value['name']
        singleton = @classes.dig(owner, 'singleton_class')
        return false if singleton && lookup_instance_method(singleton, name)
        return true if Module.instance_methods.include?(:autoload) || Module.private_instance_methods.include?(:autoload)
      end
      # A ClassRef is the represented class/module object at runtime. A bare
      # Kernel call inside `module X` still dispatches through Module/Object/
      # Kernel, while methods defined on X's singleton class can shadow it.
      # Looking at X's instance ancestors incorrectly misses Kernel and lets
      # the ordinary dispatcher reject `require` in module/class bodies.
      owner = if receiver == @main_object
                'Object'
              elsif value && value['kind'] == 'ClassRef'
                core_class(receiver)
              else
                core_class(receiver)
              end
      return false unless %w[Object Kernel].include?(owner) || (@classes.key?(owner) && definition_ancestors(owner).include?('Object'))
      represented_singleton = value && value['kind'] == 'ClassRef' && @classes.dig(value['name'], 'singleton_class')
      singleton = represented_singleton || @classes.dig(owner, 'singleton_class')
      return false if lookup_instance_method(owner, name) || (singleton && lookup_instance_method(singleton, name))
      # Intercept only the concrete built-in Kernel loader selected by normal
      # method lookup. A user method, a native alias, or an unrelated object's
      # method is left to ordinary dispatch.
      return false unless Kernel.private_instance_methods.include?(name.to_sym) || Kernel.public_instance_methods.include?(name.to_sym)
      ancestors = definition_ancestors(owner)
      kernel_index = ancestors.index('Kernel')
      return false unless kernel_index
      ancestors[0..kernel_index].each do |ancestor|
        return false if @classes[ancestor].fetch('undefined_methods', []).include?(name)
        return false if @methods.key?("#{ancestor}##{name}") || @method_native_aliases.key?("#{ancestor}##{name}")
      end
      true
    end

    def source_loader_dispatch(receiver, name, args, call, record, ins, kwargs, block)
      block ||= kwargs[:block]
      keywords = kwargs.fetch(:keywords, [])
      unsupported(record, ins, 'loader calls with a block or keywords are not supported') if block || !keywords.empty?
      expected_args = {'require'=>[1],'require_relative'=>[1],'load'=>[1,2],'autoload'=>[2]}.fetch(name)
      unsupported(record, ins, "#{name} argument count is not supported") unless expected_args.include?(args.length)
      feature_arg = name == 'autoload' ? args[1] : args[0]
      runtime_feature = source_loader_string(feature_arg)
      literal_match = call['literal'] && runtime_feature == call['feature']
      unresolved_literal = literal_match && call['resolution'] == 'unresolved' && %w[require require_relative load].include?(name)
      dynamic_autoload = name == 'autoload' && !literal_match && !runtime_feature.nil?
      unless (literal_match && (call['resolved_path'] || name == 'autoload' || call['resolution'] == 'host_initialization_api' || unresolved_literal)) || dynamic_autoload
        unsupported(record, ins, "dynamic #{name} target is not statically resolved")
      end
      path = call['resolved_path'] && File.expand_path(call['resolved_path'])
      case name
      when 'require', 'require_relative'
        return source_loader_missing_literal(name, call, record, ins) if unresolved_literal
        return source_loader_host_require(call, record, ins) if call['resolution'] == 'host_initialization_api'
        return source_loader_core_require(call, record, ins) if call['resolution'] == 'core_api'
        source_loader_require(path, call, record, ins)
      when 'load'
        wrapped = args.length > 1 && args[1] != false && !args[1].nil?
        unsupported(record, ins, 'load wrap=true is not implemented') if wrapped
        return source_loader_missing_literal(name, call, record, ins) if unresolved_literal
        source_loader_load(path, call, record, ins)
      when 'autoload'
        source_loader_autoload(receiver, args, runtime_feature, path, call, record, ins)
      else
        super
      end
    end

    def source_scanner_new_selected?(class_ref)
      owner = class_ref['name']
      return false unless @classes.dig(owner, 'host_initialization_api') == 'strscan'
      return false if lookup_instance_method(owner, 'initialize')
      singleton = @classes.dig(owner, 'singleton_class')
      return false if singleton && lookup_instance_method(singleton, 'new')
      return false if @methods.key?('Class#new') || @method_native_aliases.key?('Class#new')
      true
    end

    def source_loader_scanner_new(args, record, ins, kwargs, block)
      block ||= kwargs[:block]
      keywords = kwargs.fetch(:keywords, [])
      unsupported(record, ins, 'StringScanner.new accepts one String and no keywords or block') unless args.length == 1 && (keywords.nil? || keywords.empty?) && !block
      source = source_loader_string(args[0])
      source_object = core_object(args[0])
      unsupported(record, ins, 'StringScanner.new requires a guest String') unless source && source_object && source_object['kind'] == 'String'
      require 'strscan'
      scanner_id = @source_loader_host_scanner_next
      @source_loader_host_scanner_next += 1
      guest_ref = allocate('HostStringScanner', 'class'=>'StringScanner', 'scanner_id'=>scanner_id)
      @source_loader_host_scanners[scanner_id] = {
        'scanner'=>::StringScanner.new(source), 'guest_string'=>args[0], 'last_bytes'=>source.b
      }
      guest_ref
    end

    def source_loader_scanner_dispatch(receiver, name, args, record, ins, kwargs, block)
      block ||= kwargs[:block]
      keywords = kwargs.fetch(:keywords, [])
      unsupported(record, ins, 'StringScanner host bridge does not support blocks or keywords') if block || (keywords && !keywords.empty?)
      entry = @source_loader_host_scanners[core_object(receiver).fetch('scanner_id')]
      unsupported(record, ins, 'StringScanner host scanner registry entry is missing') unless entry
      scanner = entry.fetch('scanner')
      source_object = core_object(entry.fetch('guest_string'))
      current_source = source_object && source_object['kind'] == 'String' ? [source_object.fetch('bytes')].pack('H*').force_encoding(Encoding::UTF_8) : nil
      unsupported(record, ins, 'StringScanner backing guest String disappeared') unless current_source
      if current_source.b != entry.fetch('last_bytes')
        scanner.string.replace(current_source)
        entry['last_bytes'] = current_source.b
      end
      result = case name
               when 'string'
                 unsupported(record, ins, 'StringScanner#string takes no arguments') unless args.empty?
                 entry.fetch('guest_string')
               when 'string='
                 unsupported(record, ins, 'StringScanner#string= takes one guest String') unless args.length == 1 && core_object(args[0])&.[]('kind') == 'String'
                 next_source = source_loader_string(args[0])
                 scanner.string = next_source
                 entry['guest_string'] = args[0]
                 entry['last_bytes'] = next_source.b
                 args[0]
               when 'eos?'
                 unsupported(record, ins, 'StringScanner#eos? takes no arguments') unless args.empty?
                 scanner.eos?
               when 'pos'
                 unsupported(record, ins, 'StringScanner#pos takes no arguments') unless args.empty?
                 scanner.pos
               when 'pos='
                 unsupported(record, ins, 'StringScanner#pos= takes one Integer') unless args.length == 1 && args[0].is_a?(Integer)
                 scanner.pos = args[0]
               when 'getch'
                 unsupported(record, ins, 'StringScanner#getch takes no arguments') unless args.empty?
                 scanner.getch
               when 'peek'
                 unsupported(record, ins, 'StringScanner#peek takes one Integer') unless args.length == 1 && args[0].is_a?(Integer)
                 scanner.peek(args[0])
               when 'scan', 'scan_until'
                 unsupported(record, ins, "StringScanner##{name} takes one pattern") unless args.length == 1
                 pattern = source_loader_scanner_pattern(args[0], record, ins)
                 scanner.public_send(name, pattern)
               when '[]'
                 unsupported(record, ins, 'StringScanner#[] takes one Integer') unless args.length == 1 && args[0].is_a?(Integer)
                 scanner[args[0]]
               else
                 unsupported(record, ins, "StringScanner host API method unsupported: #{name}")
               end
      result.is_a?(Hash) && result.key?('ref') ? result : source_loader_scanner_result(result)
    rescue ArgumentError, TypeError => error
      unsupported(record, ins, "StringScanner host API argument rejected: #{error.message}")
    end

    def source_loader_scanner_pattern(value, record, ins)
      string = source_loader_string(value)
      return string if string
      object = core_object(value)
      if object && object['kind'] == 'Instance' && object['class'] == 'Regexp'
        ivars = object.fetch('ivars', {})
        source = source_loader_string(ivars['@source'])
        options = ivars['@options']
        unsupported(record, ins, 'StringScanner Regexp needs supported @source and @options') unless source && options.is_a?(Integer) && options.between?(0, 7)
        return Regexp.new(source, options)
      end
      unsupported(record, ins, 'StringScanner pattern must be a guest String or Regexp')
    end

    def source_loader_scanner_result(value)
      return allocate('String', 'bytes'=>value.b.unpack1('H*'), 'encoding'=>'binary') if value.is_a?(String)
      value
    end

    def source_loader_host_require(call, record, ins)
      feature = call.fetch('feature')
      key = "host-api:#{feature}"
      state = @source_loader_states[key]
      if state == :loading || state == :loaded
        @source_loader_events << {'kind'=>'host_require','feature'=>feature,'result'=>false,'state'=>state.to_s,'caller'=>@source_loader_record_paths[record[:id]],'pc'=>ins[:pc]}
        return false
      end
      @source_loader_states[key] = :loading
      require 'strscan'
      if @classes.key?('StringScanner') && @classes.dig('StringScanner', 'host_initialization_api') != 'strscan'
        unsupported(record, ins, 'strscan host API conflicts with a guest-defined StringScanner class')
      end
      existing = @classes.dig('Object', 'constants', 'StringScanner')
      if existing && @classes.dig('StringScanner', 'host_initialization_api') != 'strscan'
        unsupported(record, ins, 'strscan host API conflicts with an existing guest StringScanner constant')
      end
      klass_id = (@classes.values.map { |entry| entry['id'] }.max || 0) + 1
      @classes['StringScanner'] ||= {'id'=>klass_id,'super'=>@classes.fetch('Object').fetch('id'),'builtin'=>true,'host_initialization_api'=>'strscan','native_methods'=>SCANNER_SUPPORTED_METHODS.drop(1)}
      @classes['Object']['constants'] ||= {}
      @classes['Object']['constants']['StringScanner'] = class_value('StringScanner')
      @source_loader_states[key] = :loaded
      @source_loader_events << {'kind'=>'host_require','feature'=>feature,'result'=>true,'state'=>'loaded','scope'=>'capture initialization only','caller'=>@source_loader_record_paths[record[:id]],'pc'=>ins[:pc]}
      true
    rescue Exception
      @source_loader_states.delete(key)
      raise
    end

    def source_loader_core_require(call, record, ins)
      api = call.fetch('core_api')
      key = "core-api:#{api.fetch('name')}"
      state = @source_loader_states[key]
      if state == :loading || state == :loaded
        @source_loader_events << {
          'kind'=>'core_require','feature'=>call.fetch('feature'),'result'=>false,'state'=>state.to_s,
          'gem_version'=>api.fetch('version'),'resolved_path'=>call.fetch('resolved_path'),
          'implementation'=>api.fetch('implementation'),'caller'=>@source_loader_record_paths[record[:id]],'pc'=>ins[:pc]
        }
        return false
      end
      source_loader_provide_socket_constants!(record, ins) if api.fetch('name') == 'socket'
      source_loader_provide_date_bootstrap!(record, ins) if api.fetch('name') == 'date_core'
      source_loader_provide_monitor!(record, ins) if api.fetch('name') == 'monitor'
      source_loader_provide_fiber!(record, ins) if api.fetch('name') == 'fiber'
      @source_loader_states[key] = :loaded
      @source_loader_events << {
        'kind'=>'core_require','feature'=>call.fetch('feature'),'result'=>true,'state'=>'loaded',
        'gem_version'=>api.fetch('version'),'resolved_path'=>call.fetch('resolved_path'),
        'implementation'=>api.fetch('implementation'),'caller'=>@source_loader_record_paths[record[:id]],'pc'=>ins[:pc]
      }
      true
    end

    def source_loader_provide_socket_constants!(record, ins)
      root_constants = (@classes.fetch('Object')['constants'] ||= {})
      existing = root_constants['Socket']
      if existing
        object = core_object(existing)
        unsupported(record, ins, 'socket constants core conflicts with an existing Socket binding') unless
          object && object['kind'] == 'ClassRef' && object['name'] == 'Socket' && @classes['Socket']&.[]('socket_core') == 'ipaddr-constants-v1'
      elsif @classes.key?('Socket')
        unsupported(record, ins, 'socket constants core conflicts with an existing Socket class')
      else
        next_id = (@classes.values.map { |entry| entry['id'] }.compact + ClosureValues::CLASS_IDS.values).max + 1
        @classes['Socket'] = {
          'id'=>next_id, 'super'=>@classes.fetch('Object').fetch('id'), 'builtin'=>true,
          'socket_core'=>'ipaddr-constants-v1',
          # Linux ABI values used by the Ruby 4 toolchain. This deliberately
          # supplies family identifiers only; it does not emulate sockets.
          'constants'=>{'AF_UNSPEC'=>0,'AF_INET'=>2,'AF_INET6'=>10}
        }
        root_constants['Socket'] = class_value('Socket')
      end
      expected = {'AF_UNSPEC'=>0,'AF_INET'=>2,'AF_INET6'=>10}
      constants = @classes.fetch('Socket').fetch('constants', {})
      expected.each do |name, value|
        if constants.key?(name) && constants[name] != value
          unsupported(record, ins, "socket constants core conflicts with Socket::#{name}")
        end
        constants[name] = value
      end
    end

    def source_loader_provide_date_bootstrap!(record, ins)
      root_constants = (@classes.fetch('Object')['constants'] ||= {})
      existing = root_constants['Date']
      if existing
        object = core_object(existing)
        unsupported(record, ins, 'date_core bootstrap conflicts with an existing Date binding') unless
          object && object['kind'] == 'ClassRef' && object['name'] == 'Date' && @classes['Date']&.[]('date_core') == 'bootstrap-only-v1'
      elsif @classes.key?('Date')
        unsupported(record, ins, 'date_core bootstrap conflicts with an existing Date class')
      else
        next_id = (@classes.values.map { |entry| entry['id'] }.compact + ClosureValues::CLASS_IDS.values).max + 1
        @classes['Date'] = {
          'id'=>next_id, 'super'=>@classes.fetch('Object').fetch('id'), 'builtin'=>true,
          'date_core'=>'bootstrap-only-v1'
        }
        root_constants['Date'] = class_value('Date')
      end
    end

    def source_loader_provide_monitor!(record, ins)
      root_constants = (@classes.fetch('Object')['constants'] ||= {})
      existing = root_constants['Monitor']
      if existing
        object = core_object(existing)
        unsupported(record, ins, 'monitor core conflicts with an existing Monitor class') unless
          object && object['kind'] == 'ClassRef' && object['name'] == 'Monitor' && @classes['Monitor']&.[]('monitor_core') == 'reentrant-lock-v1'
        return
      end
      next_id = (@classes.values.map { |entry| entry['id'] }.compact + ClosureValues::CLASS_IDS.values).max + 1
      @classes['Monitor'] = {
        'id'=>next_id, 'super'=>@classes.fetch('Object').fetch('id'), 'builtin'=>true,
        'monitor_core'=>'reentrant-lock-v1',
        'native_methods'=>%w[initialize enter exit try_enter synchronize mon_locked? mon_owned? mon_check_owner wait_for_cond]
      }
      root_constants['Monitor'] = class_value('Monitor')
    end

    def source_loader_provide_fiber!(_record, _ins)
      root_constants = (@classes.fetch('Object')['constants'] ||= {})
      fiber_id = (@classes.values.map { |entry| entry['id'] }.compact + ClosureValues::CLASS_IDS.values).max + 1
      @classes['Fiber'] ||= {'id'=>fiber_id,'super'=>@classes.fetch('Object').fetch('id'),'builtin'=>true,'native_methods'=>%w[current]}
      root_constants['Fiber'] ||= class_value('Fiber')
    end

    def source_loader_require(path, call, record, ins)
      if call['resolution'] == 'native'
        # Native code is never executed. Model its absence to guest Ruby as a
        # LoadError so the ordinary optional-extension rescue path can run.
        # The feature is not added to loaded states and every retry fails.
        feature=call['feature'] || path
        @source_loader_events << {
          'kind'=>'native_require','feature'=>feature,'path'=>path,'resolution'=>'native',
          'result'=>'error','state'=>'failed','exception_class'=>'LoadError','loaded'=>false,
          'caller'=>@source_loader_record_paths[record[:id]],'pc'=>ins && ins[:pc]
        }
        raise initializer_exception('LoadError',"cannot load such file -- #{feature}")
      end
      state = @source_loader_states[path]
      if state == :loading || state == :loaded
        @source_loader_events << {'kind'=>'require','path'=>path,'result'=>false,'state'=>state.to_s,'caller'=>@source_loader_record_paths[record[:id]],'pc'=>ins && ins[:pc]}
        return false
      end
      root = @source_loader_roots[path]
      unsupported(record, ins, "resolved Ruby source missing from bundle: #{path}") unless root
      @source_loader_states[path] = :loading
      event = {'kind'=>'require','path'=>path,'result'=>nil,'state'=>'loading','caller'=>@source_loader_record_paths[record[:id]],'pc'=>ins && ins[:pc]}
      @source_loader_events << event
      begin
        execute(root, @main_object, [])
        @source_loader_states[path] = :loaded
        event['result'] = true
        event['state'] = 'loaded'
      rescue Exception
        @source_loader_states.delete(path)
        event['result'] = 'error'
        event['state'] = 'failed'
        raise
      end
      true
    end

    def source_loader_missing_literal(kind, call, record, ins)
      feature = call.fetch('feature')
      message_path = if kind == 'require_relative'
                       File.expand_path(feature, File.dirname(@source_loader_record_paths.fetch(record[:id])))
                     else
                       feature
                     end
      event_kind = kind == 'require_relative' ? 'require' : kind
      @source_loader_events << {
        'kind'=>event_kind, 'call_kind'=>kind, 'feature'=>feature, 'resolution'=>'unresolved',
        'result'=>'error', 'state'=>'failed', 'exception_class'=>'LoadError',
        'caller'=>@source_loader_record_paths[record[:id]],
        'pc'=>ins && ins[:pc]
      }
      raise initializer_exception('LoadError', "cannot load such file -- #{message_path}")
    end

    def source_loader_load(path, _call, record, ins)
      if File.extname(path).match?(/\.(?:so|bundle)\z/) || !@source_loader_roots.key?(path)
        unsupported(record, ins, "load target unsupported: #{path}")
      end
      @source_loader_events << {'kind'=>'load','path'=>path,'result'=>true,'caller'=>@source_loader_record_paths[record[:id]],'pc'=>ins[:pc]}
      execute(@source_loader_roots.fetch(path), @main_object, [])
      true
    end

    def source_loader_autoload(receiver, args, feature, planned_path, call, record, ins)
      owner = core_object(receiver)&.fetch('name', nil)
      owner ||= 'Object' if receiver == @main_object
      unsupported(record, ins, 'autoload receiver must be a captured class or module') unless owner && @classes.key?(owner)
      runtime_name = args[0].is_a?(Hash) && args[0].key?('symbol') && @intern_symbols.key(args[0]['symbol'])
      name = runtime_name
      unsupported(record, ins, 'autoload constant name must be a Symbol') unless name && name.match?(/\A[A-Z][A-Za-z0-9_]*\z/)
      unsupported(record, ins, 'autoload feature must be a String') unless feature
      path, resolution = if planned_path && feature == call['feature']
                           [planned_path, call['resolution']]
                         else
                           ChiburuPrototype::SourceLoaderPlan.resolve_runtime('autoload', feature, @source_loader_load_path)
                         end
      if @classes.dig(owner, 'constants')&.key?(name)
        @source_loader_events << {'kind'=>'autoload_register_skipped','owner'=>owner,'constant'=>name,'feature'=>feature,'resolved_path'=>path,'resolution'=>resolution,'reason'=>'constant already defined','caller'=>@source_loader_record_paths[record[:id]],'pc'=>ins[:pc]}
        return nil
      end
      @source_autoloads[[owner, name]] = {'owner'=>owner,'name'=>name,'feature'=>feature,'path'=>path,'resolution'=>resolution,'state'=>'pending'}
      @source_loader_events << {'kind'=>'autoload_register','owner'=>owner,'constant'=>name,'feature'=>feature,'resolved_path'=>path,'resolution'=>resolution,'caller'=>@source_loader_record_paths[record[:id]],'pc'=>ins[:pc]}
      nil
    end

    def source_autoload_fire(owner, name, record, ins)
      return unless @source_autoloads
      entry = @source_autoloads[[owner, name]]
      return unless entry && entry['state'] == 'pending'
      if entry['resolution'] == 'native'
        unsupported(record, ins, "autoload native extension unsupported: #{entry['feature']}")
      end
      unless entry['resolution'] == 'ruby' && entry['path']
        unsupported(record, ins, "autoload feature unresolved: #{entry['feature']}")
      end
      root = @source_loader_roots[entry['path']]
      unsupported(record, ins, "autoload Ruby source missing from bundle: #{entry['path']}") unless root
      entry['state'] = 'loading'
      @source_loader_events << {'kind'=>'autoload_fire','owner'=>owner,'constant'=>name,'feature'=>entry['feature'],'resolved_path'=>entry['path']}
      begin
        if @source_loader_states[entry['path']] == :loading
          # Ruby's feature already being in progress suppresses another file
          # execution; the ensuing normal constant lookup decides NameError.
        elsif @source_loader_states[entry['path']] == :loaded
          # A prior require fulfilled the feature. Autoload must not run it a
          # second time just because the constant lookup arrived later.
        else
          source_loader_require(entry['path'], {'resolution'=>entry['resolution']}, record, ins)
        end
        @source_autoloads.delete([owner,name])
      rescue Exception
        # Ruby retries a failed autoload when the constant is requested again.
        entry['state'] = 'pending'
        raise
      end
    end

    def source_loader_string(value)
      object = core_object(value)
      return unless object && object['kind'] == 'String'
      [object.fetch('bytes')].pack('H*').force_encoding(Encoding::UTF_8)
    rescue ArgumentError
      nil
    end

  end
  GuestVM.prepend(GuestSourceLoader)
end
