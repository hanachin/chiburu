# frozen_string_literal: true

module ChiburuBuild
  # Only a rackup entry needs a wrapper before compilation. Keep its
  # original path for require_relative and source locations.
  class AppPreparation
    include Rake::DSL
    attr_reader :manifest

    def initialize(pipeline, gemfile:)
      @pipeline = pipeline
      @entry = File.realpath(pipeline.entry)
      @directory = File.join(pipeline.directory, 'app-prepare')
      @manifest = File.join(@directory, 'manifest.json')
      @gemfile = gemfile
    end

    def install
      name = File.basename(@entry)
      bundle_files = @gemfile ? [@gemfile, @gemfile + '.lock'].select { |path| File.file?(path) } : []
      state = {'root' => File.dirname(@entry), 'entry' => name, 'entry_source' => @entry,
               'sources' => {}, 'stages' => [], 'dependencies' => [@entry, *bundle_files]}
      state['source_sha256'] = Digest::SHA256.file(@entry).hexdigest if ENV['CHIBURU_EDIT_SESSION']
      input = @pipeline.stamp('app-prepare-input', state)
      if File.extname(@pipeline.entry) == '.ru'
        require_relative '../host/rackup_source'
        config = @pipeline.stamp('app-prepare-rack_builder', [Prism::VERSION, RUBY_VERSION])
        wrapper = File.join(@directory, 'rack_builder', File.basename(name, '.*') + '.rb')
        implementation = File.expand_path('../host/rackup_source.rb', __dir__)
        file wrapper => [input, @entry, config, __FILE__, implementation] do
          Pipeline.write(wrapper, ChiburuWIT::RackupSource.wrap(File.read(@entry, encoding: 'UTF-8'), @entry))
        end
        result = File.join(@directory, 'rack_builder.json')
        file result => [input, wrapper] do
          @pipeline.json_write(result, state.merge('sources' => {name => wrapper}, 'entry_source' => wrapper,
                                                   'stages' => ['rack_builder']))
        end
        desc 'Prepare the Rack entry point'
        task 'app:prepare:rack_builder' => result
        input = result
      end

      selection = @pipeline.stamp('app-prepare-selection', input)
      file manifest => [selection, input, __FILE__] do
        Pipeline.write(manifest, File.binread(input))
      end
      desc 'Prepare the application entry point before mrbc'
      task 'app:prepare' => manifest
    end

    def prepared_sources
      state = JSON.parse(File.read(manifest))
      state.fetch('sources').to_h { |key, output| [File.expand_path(key, state.fetch('root')), output] }
    end
  end
end
