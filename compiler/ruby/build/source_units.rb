# frozen_string_literal: true
require 'digest'
require 'rake'

module ChiburuBuild
  # A separate file task per stable Ruby source. The normalized RITE, lowering
  # manifests and debug-source remapping are one atomic product.
  class SourceUnits
    include Rake::DSL
    attr_reader :summary
    def initialize(directory:, dependencies:, writer:, measure:)
      @directory=directory
      @dependencies=dependencies
      @writer=writer
      @measure=measure
      @summary={'compiled'=>[],'reused'=>[]}
    end
    def fetch(source)
      key = File.expand_path(source)
      # A restart after an editor save must also handle restored mtimes.
      key += "\0" + Digest::SHA256.file(source).hexdigest if ENV['CHIBURU_EDIT_SESSION']
      path=File.join(@directory,Digest::SHA256.hexdigest(key)+'.json')
      fresh=nil
      unless Rake::Task.task_defined?(path)
        file path => [source,*@dependencies] do
          @measure.call do
            fresh=yield
            @writer.call(path,fresh)
          end
        end
      end
      Rake::Task[path].invoke
      summary.fetch(fresh ? 'compiled' : 'reused') << source
      fresh || JSON.parse(File.read(path))
    end
  end
end
