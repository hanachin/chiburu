# frozen_string_literal: true

require 'digest'
require 'pathname'

module ChiburuBuild
  # Every transform reads the preceding version of a source under its original
  # logical name. Rake owns ordering and invalidation through the stage manifests.
  class AppPreparation
    include Rake::DSL
    attr_reader :manifest

    def initialize(pipeline, views:, gemfile:, routes: nil)
      @pipeline = pipeline
      @entry = File.realpath(pipeline.entry)
      @root = File.dirname(@entry)
      @directory = File.join(pipeline.directory, 'app-prepare')
      @views = views
      @routes = routes
      @gemfile = gemfile
      @sources = {}
    end

    def install
      bundle_files = @gemfile ? [@gemfile, @gemfile + '.lock'].select { |path| File.file?(path) } : []
      base = {'root' => @root, 'entry' => relative(@entry), 'entry_source' => @entry,
              'sources' => {}, 'stages' => [], 'dependencies' => [@entry, *bundle_files]}
      @previous = @pipeline.stamp('app-prepare-input', base)

      if sinatra_bundle?
        install_views('sinatra')
      elsif !@views.empty?
        install_views('erb')
      end
      if @routes
        require_relative 'sinatra_routes'
        transform('sinatra_routes', {@routes => [SinatraRoutes::ADAPTER]}, settings: Prism::VERSION,
                  implementation: File.expand_path('sinatra_routes.rb', __dir__)) do |source, origin|
          SinatraRoutes.expand(source, origin)
        end
      end
      install_rack_builder if File.extname(@pipeline.entry) == '.ru'

      @manifest = File.join(@directory, 'manifest.json')
      selection = @pipeline.stamp('app-prepare-selection', @previous)
      file manifest => [selection, @previous, __FILE__] do
        Pipeline.write(manifest, File.binread(@previous))
      end
      desc 'Prepare the selected application sources before mrbc'
      task 'app:prepare' => manifest
    end

    def prepared_sources
      state = JSON.parse(File.read(manifest))
      state.fetch('sources').to_h { |key, output| [File.expand_path(key, state.fetch('root')), output] }
    end

    private

    def install_views(name)
      require_relative '../capture/erb_views'
      inputs = @views.transform_values do |dir|
        Dir.glob('**/*.erb', base: dir).sort.map { |path| File.join(dir, path) }
      end
      transform(name, inputs, settings: [@views, ERB.version, Prism::VERSION],
                implementation: File.expand_path('../capture/erb_views.rb', __dir__)) do |source, origin|
        ChiburuPrototype::RubyIR::ErbViews.new(origin, @views.fetch(origin)).expand(source)
      end
    end

    def install_rack_builder
      require_relative '../host/rackup_source'
      transform('rack_builder', {@entry => []}, settings: Prism::VERSION,
                implementation: File.expand_path('../host/rackup_source.rb', __dir__)) do |source, origin|
        ChiburuWIT::RackupSource.wrap(source, origin)
      end
    end

    # inputs maps each original absolute path to the external files it reads.
    # A new transform only supplies these inputs, its settings and a Ruby rewrite.
    def transform(name, inputs, settings:, implementation:)
      previous = @previous
      config = @pipeline.stamp("app-prepare-#{name}", [previous, inputs, settings, RUBY_VERSION])
      changes = inputs.to_h do |origin, dependencies|
        key = relative(origin)
        input = @sources.fetch(key, origin)
        id = Digest::SHA256.hexdigest(key)[0, 16]
        output = File.join(@directory, name, id, File.basename(origin, '.*') + '.rb')
        file output => [previous, input, *dependencies, config, __FILE__, implementation] do
          Pipeline.write(output, yield(File.read(input, encoding: 'UTF-8'), origin))
        end
        [key, output]
      end
      result = File.join(@directory, "#{name}.json")
      file result => [previous, *changes.values, config, __FILE__, implementation] do
        state = JSON.parse(File.read(previous))
        state.fetch('sources').merge!(changes)
        state['entry_source'] = state['sources'].fetch(state.fetch('entry'), @entry)
        state.fetch('stages') << name
        state['dependencies'] = (state.fetch('dependencies') + inputs.keys + inputs.values.flatten).uniq.sort
        @pipeline.json_write(result, state)
      end
      desc "Prepare the #{name} application sources"
      task "app:prepare:#{name}" => result
      @sources.merge!(changes)
      @previous = result
    end

    def relative(path)
      Pathname.new(path).relative_path_from(Pathname.new(@root)).to_s
    end

    def sinatra_bundle?
      return false unless @gemfile

      # Use Bundler's Gemfile DSL in isolation from Rake's own bundle. A lock
      # also allows indirect dependencies to select the stage.
      script = <<~'CODE'
        definition = Bundler.definition
        specs = File.file?(Bundler.default_lockfile) ? definition.resolve : definition.dependencies
        puts specs.any? { |spec| spec.name == 'sinatra' }
      CODE
      out, status = Open3.capture2e({'BUNDLE_GEMFILE' => @gemfile}, RbConfig.ruby, '-rbundler', '-e', script)
      raise ArgumentError, "cannot read #{@gemfile}: #{out}" unless status.success?
      out.lines.last&.strip == 'true'
    end
  end
end
