# frozen_string_literal: true
require 'json'
require 'pathname'
require 'digest'
require 'prism'
require 'rbconfig'

module ChiburuPrototype
  # Static inventory for project capture. This records loader callsites without
  # pretending that a dependency graph is an execution order. Calls stay at
  # their original source offsets so a runtime can dispatch nested loads at the
  # point Ruby executes them.
  class SourceLoaderPlan
    VERSION = 'source-loader-callsite-v1'
    CALLS = %i[require require_relative load autoload].freeze
    # These standard library wrappers rescue LoadError and provide their own
    # Ruby methods. Only skip their optional accelerators at those call sites.
    PORTABLE_FALLBACKS = {
      'erb/escape' => 'erb/util.rb',
      'cgi/escape.so' => 'cgi/escape.rb'
    }.freeze
    STANDARD_FEATURES = {
      'json' => 'chiburu/json.rb',
      'chiburu/cloudflare' => 'chiburu/cloudflare.rb',
      'chiburu/cloudflare/access' => 'chiburu/cloudflare/access.rb',
      'chiburu/yaml' => 'chiburu/yaml.rb',
      'chiburu/openssl' => 'chiburu/openssl.rb',
      'chiburu/rack' => 'chiburu/rack.rb',
      'chiburu/rack/session_data' => 'chiburu/rack/session_data.rb',
      'rack/session/cookie' => 'chiburu/rack/session_cookie.rb',
      'chiburu/sinatra' => 'chiburu/sinatra.rb'
    }.freeze

    def self.standard_feature(kind, feature)
      # An autoload ultimately requires the same feature. Resolve both to
      # one path so an explicit require cannot install a second copy.
      return unless %w[require autoload].include?(kind.to_s)

      relative = STANDARD_FEATURES[feature.delete_suffix('.rb')]
      File.expand_path("../../../../lib/#{relative}", __dir__) if relative
    end

    # Runtime autoload may receive a feature computed by guest code. Keep its
    # candidate order identical to the static planner without compiling or
    # requiring the target while the registration executes.
    def self.resolve_runtime(kind, feature, load_path, caller_path: nil)
      if (path = standard_feature(kind, feature))
        return [File.realpath(path), 'ruby']
      end

      candidates = if kind.to_s == 'require_relative'
                     raise ArgumentError, 'require_relative needs a source path' unless caller_path
                     base = File.expand_path(feature, File.dirname(caller_path))
                     runtime_candidates(kind, base)
                   elsif kind.to_s == 'load'
                     [File.expand_path(feature, Dir.pwd), *load_path.map { |directory| File.expand_path(feature, directory) }]
                   else
                     load_path.flat_map { |directory| runtime_candidates(kind, File.expand_path(feature, directory)) }
                   end
      found = candidates.find { |candidate| File.file?(candidate) }
      return [nil, 'unresolved'] unless found
      path = File.realpath(found)
      extension = File.extname(path)
      native = [".#{RbConfig::CONFIG.fetch('DLEXT')}", '.so', '.bundle'].uniq.include?(extension)
      [path, native ? 'native' : 'ruby']
    rescue ArgumentError, SystemCallError
      [nil, 'unresolved']
    end

    def self.runtime_candidates(kind, base)
      return [base] if kind.to_s == 'load'
      return [base] if File.extname(base) == '.rb'
      native_extension = ".#{RbConfig::CONFIG.fetch('DLEXT')}"
      # CRuby accepts require "name.so" as an alias for the native suffix.
      return ["#{base.delete_suffix('.so')}#{native_extension}", base].uniq if File.extname(base) == '.so'
      return [base] if File.extname(base) == native_extension

      extensions = ['.rb', native_extension, '.so', '.bundle'].uniq
      extensions.map { |extension| "#{base}#{extension}" } + [base]
    end

    class Calls < Prism::Visitor
      attr_reader :items
      def initialize(path, source)
        @path, @source, @items = path, source, []
      end
      def visit_call_node(node)
        if CALLS.include?(node.name)
          args = node.arguments&.arguments || []
          feature = node.name == :autoload ? args[1] : args.first
          literal = feature.is_a?(Prism::StringNode) ? feature.unescaped : nil
          literal = feature.value.to_s if feature.is_a?(Prism::SymbolNode)
          @items << {
            'kind' => node.name.to_s,
            'feature' => literal,
            'constant' => (args.first.value.to_s if node.name == :autoload && args.first.is_a?(Prism::SymbolNode)),
            'literal' => !literal.nil?,
            'explicit_receiver' => !node.receiver.nil?,
            'source_path' => @path,
            'line' => node.location.start_line,
            'column' => node.location.start_column,
            'start_offset' => node.location.start_offset,
            'end_offset' => node.location.end_offset,
            'wrap' => node.name == :load ? (args[1].is_a?(Prism::TrueNode)) : nil
          }
        end
        super
      end
    end

    def initialize(entry, load_path: nil, gemfile: nil, bootstrap_features: nil, prepared_sources: {})
      @entry = File.realpath(entry)
      @prepared_sources = prepared_sources
      @gemfile = gemfile && File.expand_path(gemfile)
      @bundler_specs = []
      if @gemfile
        require 'bundler'
        ENV['BUNDLE_GEMFILE'] = @gemfile
        Bundler.setup
        @bundler_specs = Bundler.load.specs.map do |spec|
          { 'name' => spec.name, 'version' => spec.version.to_s, 'path' => spec.full_gem_path }
        end
      end
      requested_load_path = load_path.nil? ? [] : Array(load_path)
      @load_path = (requested_load_path + $LOAD_PATH).map { |path| File.expand_path(path) }.uniq
      # Explicit -r/--require features are ordinary guest source units that
      # run before the entry. Never infer guest RubyGems availability merely
      # from the host Bundler process.
      @bootstrap_features = Array(bootstrap_features).map(&:to_s)
      @bootstrap_feature_paths = @bootstrap_features.map do |feature|
        path, resolution = resolve('require', feature, @entry)
        unless path && resolution == 'ruby'
          raise ArgumentError, "guest bootstrap feature must resolve to Ruby source: #{feature} (#{resolution})"
        end
        {'feature'=>feature, 'path'=>path}
      end
      @files = {}
      @calls = []
    end

    def build(additional: [])
      # Keep already planned units, including the temporary Rack entry, when
      # a computed autoload feature brings in a new transitive dependency.
      queue = @files.empty? ? [*@bootstrap_feature_paths.map { |item| item.fetch('path') }, @entry] : []
      queue.concat(additional)
      until queue.empty?
        path = File.realpath(queue.shift)
        next if @files.key?(path)
        source = File.binread(@prepared_sources.fetch(path, path)).force_encoding(Encoding::UTF_8)
        result = Prism.parse(source, filepath: path)
        unless result.success?
          raise ArgumentError, "#{path}: Ruby parse failed: #{result.errors.map(&:message).join('; ')}"
        end
        visitor = Calls.new(path, source)
        visitor.visit(result.value)
        rows = visitor.items.map do |call|
          if call['literal']
            call['resolved_path'], call['resolution'] = resolve(call['kind'], call['feature'], path)
            if call['resolution'] == 'core_api'
              spec = @bundler_specs.find { |candidate| candidate['name'] == 'base64' }
              call['core_api'] = {'name'=>'base64','version'=>spec.fetch('version'),'gem_path'=>spec.fetch('path'),'implementation'=>'chiburu-core-base64-v1'}
            elsif call['resolution'] == 'core_api_thread'
              call['resolution']='core_api'
              call['core_api'] = {'name'=>'thread','version'=>'builtin','gem_path'=>call['resolved_path'],'implementation'=>'chiburu-core-mutex-v1'}
            elsif call['resolution'] == 'core_api_set'
              call['resolution']='core_api'
              call['core_api'] = {'name'=>'set','version'=>'builtin','gem_path'=>call['resolved_path'],'implementation'=>'chiburu-core-set-hash-v1'}
            elsif call['resolution'] == 'core_api_socket'
              call['resolution']='core_api'
              call['core_api'] = {'name'=>'socket','version'=>'builtin','gem_path'=>call['resolved_path'],'implementation'=>'chiburu-core-ipaddr-socket-constants-v1'}
            elsif call['resolution'] == 'core_api_date_bootstrap'
              call['resolution']='core_api'
              call['core_api'] = {'name'=>'date_core','version'=>'builtin','gem_path'=>call['resolved_path'],'implementation'=>'chiburu-core-date-bootstrap-v1'}
            elsif call['resolution'] == 'core_api_monitor'
              call['resolution']='core_api'
              call['core_api'] = {'name'=>'monitor','version'=>'builtin','gem_path'=>call['resolved_path'],'implementation'=>'chiburu-core-monitor-v1'}
            elsif call['resolution'] == 'core_api_fiber'
              call['resolution']='core_api'
              call['core_api'] = {'name'=>'fiber','version'=>'builtin','gem_path'=>call['resolved_path'],'implementation'=>'chiburu-core-fiber-current-v1'}
            end
          end
          call['resolution'] ||= 'dynamic' unless call['literal']
          # These CRuby extensions call rb_require during Init_*. Link their
          # Ruby dependencies too, even when no Ruby call site mentions them.
          if %w[native host_initialization_api].include?(call['resolution'])
            dependency = {'strscan'=>'strscan/strscan', 'openssl.so'=>'digest', 'psych.so'=>'psych/syntax_error'}[call['feature']]
            if dependency
              file, kind = resolve('require', dependency, path)
              queue << file if kind == 'ruby'
            end
          end
          @calls << call
          queue << call['resolved_path'] if call['resolved_path'] && call['resolution'] == 'ruby'
          call
        end
        @files[path] = {
          'path' => path,
          'source_kind' => native_path?(path) ? 'native' : 'ruby-source',
          'sha256' => Digest::SHA256.hexdigest(source.b),
          'source_bytes' => source.bytesize,
          'callsites' => rows
        }
      end
      {
        'version' => 1,
        'kind' => VERSION,
        'entry' => @entry,
        'initialization_features' => @bootstrap_feature_paths,
        'gemfile' => @gemfile,
        'load_path' => @load_path,
        'bundler' => bundler_metadata,
        'host_initialization' => {
          'scope' => 'capture initialization only',
          'policy' => 'Gemfile dependencies are resolved on the host, but runtime behavior is bridged only through explicitly registered APIs; any unconnected API remains unsupported',
          'resolved_gem_names' => @bundler_specs.map { |spec| spec['name'] }.sort,
          'bridged_apis' => @calls.select { |row| row['resolution'] == 'host_initialization_api' }.map { |row| row['feature'] }.uniq.sort
        },
        'core_apis' => @calls.select { |row| row['resolution'] == 'core_api' }.map { |row| row['core_api'] }.uniq,
        'semantics' => {
          'execution_order' => 'callsite-driven; dependency discovery order is not execution order',
          'require_registry' => 'feature identity and states loading/loaded; loading re-entry returns false; failures remove loading state',
          'load' => 'execute on every call; wrap argument is retained',
          'autoload' => 'registration is distinct from constant-lookup firing',
          'original_path' => 'absolute realpath retained for every source unit'
        },
        'closure' => {
          'kind' => 'literal-static-source-closure',
          'compiled_ruby_files' => @files.length,
          'dynamic_callsites' => @calls.count { |row| row['resolution'] == 'dynamic' },
          'unresolved_literal_callsites' => @calls.count { |row| row['resolution'] == 'unresolved' },
          'native_callsites' => @calls.count { |row| row['resolution'] == 'native' },
          'is_complete' => @calls.none? { |row| %w[dynamic unresolved native].include?(row['resolution']) },
          'observation_policy' => 'observed execution traces are advisory and never delete statically resolved source units'
        },
        'files' => @files.values.sort_by { |row| row['path'] },
        'callsites' => @calls
      }
    end

    private

    def resolve(kind, feature, caller_path)
      if (path = self.class.standard_feature(kind, feature))
        return [File.realpath(path), 'ruby']
      end

      if kind == 'require_relative'
        base = File.expand_path(feature, File.dirname(caller_path))
        candidates = candidates_for(kind, base)
      elsif kind == 'load'
        candidates = [File.expand_path(feature, Dir.pwd), *@load_path.map { |directory| File.expand_path(feature, directory) }]
      else
        candidates = @load_path.flat_map { |directory| candidates_for(kind, File.expand_path(feature, directory)) }
      end
      found = candidates.find { |candidate| File.file?(candidate) }
      if found
        path = File.realpath(found)
        wrapper = PORTABLE_FALLBACKS[feature]
        if kind == 'require' && wrapper && caller_path.end_with?("/#{wrapper}") &&
            standard_library_source_path?(caller_path) && native_path?(path) && standard_library_native_path?(path)
          return [nil, 'ruby_fallback']
        end
        # The init-only StringScanner adapter shadows just the platform's
        # standard native feature. A project or gem strscan.rb must remain a
        # normal guest source unit, and a project extension must remain an
        # explicit native-extension blocker.
        if kind == 'require' && feature == 'strscan' && native_path?(path) && standard_library_native_path?(path)
          return [path, 'host_initialization_api']
        end
        if kind == 'require' && feature == 'base64' && (spec = @bundler_specs.find { |candidate| candidate['name'] == 'base64' })
          gem_root = File.realpath(spec.fetch('path'))
          return [path, 'core_api'] if path.start_with?(gem_root + File::SEPARATOR)
        end
        if kind == 'require' && feature == 'thread' && standard_library_source_path?(path)
          return [path, 'core_api_thread']
        end
        # Sinatra/Rack use IPAddr for host and CIDR checks. Ruby's socket.rb
        # wrapper loads socket.so, but this initialization path only needs the
        # three IP family constants supplied by Chiburu's core adapter.
        if kind == 'require' && feature == 'socket' && standard_library_source_path?(path)
          return ['builtin://socket', 'core_api_socket']
        end
        # Ruby's date_core extension normally creates Date/DateTime classes and
        # parser methods. Chiburu currently supplies only a marked bootstrap
        # class so date.rb/time.rb can load; date arithmetic remains unsupported.
        if kind == 'require' && feature == 'date_core' && native_path?(path) && standard_library_native_path?(path)
          return ['builtin://date_core', 'core_api_date_bootstrap']
        end
        # CRuby's monitor.rb is portable Ruby, while monitor.so only supplies
        # the small reentrant-lock primitive. Chiburu bridges that primitive
        # explicitly and still loads monitor.rb through the guest source loader.
        if kind == 'require' && feature == 'monitor.so' && native_path?(path) && standard_library_native_path?(path)
          return [path, 'core_api_monitor']
        end
        if kind == 'require' && feature == 'fiber' && standard_library_source_path?(path)
          return ['builtin://fiber', 'core_api_fiber']
        end
        return [path, native_path?(path) ? 'native' : 'ruby']
      else
        # Ruby 4 provides `thread` as a builtin feature without a standalone
        # thread.rb on this toolchain. Chiburu supplies the single-thread
        # Mutex API in its core library, so preserve require semantics through
        # the named core feature adapter rather than treating it as missing.
        if kind == 'require' && feature == 'thread'
          return ['builtin://thread', 'core_api_thread']
        end
        # Ruby 4 exposes Set as a builtin feature backed by the native Set
        # implementation. Chiburu already supplies Set over its guest Hash;
        # preserve require's loaded-feature semantics without importing a host
        # Set object or pretending that arbitrary native extensions load.
        if kind == 'require' && feature == 'set'
          return ['builtin://set', 'core_api_set']
        end
        if kind == 'require' && feature == 'socket'
          return ['builtin://socket', 'core_api_socket']
        end
        if kind == 'require' && feature == 'fiber'
          return ['builtin://fiber', 'core_api_fiber']
        end
        if kind == 'require' && feature == 'socket'
          return ['builtin://socket', 'core_api_socket']
        end
        # Some Rubies expose the built-in extension through a nonstandard
        # loader path. It is still only bridged when the host can prove that
        # the selected feature is the native standard StringScanner API.
        if kind == 'require' && feature == 'strscan' && (path = loaded_standard_strscan_path)
          [path, 'host_initialization_api']
        else
          [nil, 'unresolved']
        end
      end
    rescue ArgumentError, SystemCallError
      [nil, 'unresolved']
    end

    def candidates_for(kind, base)
      self.class.runtime_candidates(kind, base)
    end

    def native_path?(path)
      extension = File.extname(path)
      native_extensions = [".#{RbConfig::CONFIG.fetch('DLEXT')}", '.so', '.bundle'].uniq
      native_extensions.include?(extension)
    end

    def standard_library_source_path?(path)
      roots=[RbConfig::CONFIG['rubylibdir'],RbConfig::CONFIG['archdir']].compact.map{|root|File.expand_path(root)}
      roots.any?{|root|File.expand_path(path).start_with?(root+File::SEPARATOR)}
    end

    def standard_library_native_path?(path)
      roots = %w[rubylibdir archdir vendorlibdir vendorarchdir].filter_map do |key|
        value = RbConfig::CONFIG[key]
        File.realpath(value) if value && File.directory?(value)
      rescue SystemCallError
        nil
      end
      roots.any? { |root| path == root || path.start_with?(root + File::SEPARATOR) }
    end

    def loaded_standard_strscan_path
      require 'strscan'
      path = $LOADED_FEATURES.find { |feature| File.basename(feature).match?(/\Astrscan\.(?:#{Regexp.escape(RbConfig::CONFIG.fetch('DLEXT'))}|so|bundle)\z/) }
      path && File.realpath(path) if path && standard_library_native_path?(File.realpath(path))
    rescue LoadError, SystemCallError
      nil
    end

    def bundler_metadata
      return { 'enabled' => false } unless @gemfile
      { 'enabled' => true, 'gemfile' => @gemfile,
        'lockfile' => File.file?("#{@gemfile}.lock") ? "#{@gemfile}.lock" : nil,
        'purpose' => 'host dependency resolution only; never guest loader state',
        'resolved_specs' => @bundler_specs }
    end
  end
end
