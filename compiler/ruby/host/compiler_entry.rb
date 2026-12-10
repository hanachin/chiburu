# frozen_string_literal: true
require 'tmpdir'
require_relative 'lowering'
require_relative 'regexp-core'
require_relative 'initialization'
require_relative 'initialization_ruby2_keywords'
require_relative 'initialization_backrefs'
require_relative 'initialization_regexp_metadata'
require_relative 'initialization_constant_owner'
require_relative 'rackup_capture'
module ChiburuWIT
  def self.capture_rack(entry, source_units: nil, erb_views: {}, prepared_sources: {}, **options)
    prior=Thread.current[:chiburu_wit_rack_entry]
    prior_peers=Thread.current[:chiburu_wit_initialization_peers]
    peers=[]
    paths=%w[generated/host.rbs generated/application.rbs generated/facades-analysis.rbs].map{|path|File.join(__dir__,path)}
    ENV['CHIBURU_RBS_FILES']=JSON.generate((JSON.parse(ENV.fetch('CHIBURU_RBS_FILES','[]'))+paths).uniq)
    # Bootstrap sources can compile regular expressions before the Rack entry.
    # Install their Host facade first; preserve the no-bootstrap order.
    bootstrap=Array(options[:bootstrap_features])
    options[:bootstrap_features]=[File.join(__dir__,'regexp.rb'),*bootstrap] unless bootstrap.empty?
    Thread.current[:chiburu_wit_initialization_peers]=peers
    Thread.current[:chiburu_wit_rack_entry]=true
    Dir.mktmpdir('chiburu-wit-entry') do |dir|
      wrapper=File.join(dir,'entry.rb')
      rackup = File.extname(entry) == '.ru'
      requires = [File.join(__dir__,'application.rb'),File.join(__dir__,'regexp.rb'),File.join(__dir__,'core-profile.rb'),File.join(__dir__,'rack-boundary.rb')]
      requires << File.join(__dir__,'rackup-io.rb') if rackup
      requires << 'rack/builder' if rackup
      requires << File.expand_path(entry)
      File.write(wrapper,requires.map{|path|"require #{path.inspect}"}.join("\n")+"\n")
      unless erb_views.empty?
        require_relative '../capture/erb_views'
        erb_views = ChiburuPrototype::RubyIR::ErbViews.resolve(entry, erb_views)
      end
      capture_options = {source_units: source_units, erb_views: erb_views, prepared_sources: prepared_sources}
      capture = rackup ? RackupCapture.new(entry, **capture_options) : ChiburuPrototype::RubyIR::ProjectCapture.new(**capture_options)
      capture.capture(wrapper,**options)
    end
  ensure
    begin
      peers&.each(&:close)
    ensure
      Thread.current[:chiburu_wit_initialization_peers]=prior_peers
      Thread.current[:chiburu_wit_rack_entry]=prior
    end
  end
end
