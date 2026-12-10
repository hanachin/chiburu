# frozen_string_literal: true
require_relative '../capture/project_capture'
require_relative 'rackup_source'

module ChiburuWIT
  # Rack's DSL is executed once, by the initialization VM. Only to_app's result
  # is registered as the request root; the Builder is not a request wrapper.
  class RackupCapture < ChiburuPrototype::RubyIR::ProjectCapture
    def initialize(entry, **options)
      super(**options)
      @rackup_entry = File.realpath(entry)
    end

    def self.wrap(source, path)
      RackupSource.wrap(source, path)
    end

    private

    def compilation_source(unit, source)
      expanded = super
      return expanded if @prepared_sources.key?(@rackup_entry)
      unit.fetch('path') == @rackup_entry ? self.class.wrap(expanded,@rackup_entry) : expanded
    end

    def compile_source_unit(unit,index,dir,plan,source_path_map,on_phase)
      return super unless unit.fetch('path') == @rackup_entry
      # The same file can be a raw dependency of a .rb entry. Do not reuse its
      # raw unit cache for the entry-specific Builder transformation.
      plan['rackup_entry'] = {'path'=>@rackup_entry,'builder'=>'Rack::Builder',
        'registration'=>'Chiburu.run(builder.to_app)','phase'=>'initialization'}
      compile_uncached_unit(unit,index,dir,plan,source_path_map,on_phase)
    end
  end
end
