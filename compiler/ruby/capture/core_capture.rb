# frozen_string_literal: true
require_relative 'initialization_vm'
require_relative '../chiburu/lib/core_semantic_upgrade'
module ChiburuPrototype
 module RubyIR
  module CoreCapture
   def self.current_program(mrbc)
    @cache ||= {}
    source=CoreLibrarySource.source
    key=[File.expand_path(mrbc),Digest::SHA256.file(File.realpath(mrbc)).hexdigest,Digest::SHA256.hexdigest(source),CoreOperations::VERSION,CoreIntrinsicLinker.source_digest]
    @cache[key] ||= capture(source,mrbc)
   end
   def self.capture(source,mrbc)
    image=nil
    Dir.mktmpdir('chiburu-core-semantic') do |directory|
     core_source=File.join(directory,'core.rb');core_binary=File.join(directory,'core.mrb')
     app_source=File.join(directory,'bootstrap.rb');app_binary=File.join(directory,'bootstrap.mrb')
     File.write(core_source,source);File.write(app_source,CoreSemanticUpgrade::BOOTSTRAP_SOURCE)
     [[core_source,core_binary],[app_source,app_binary]].each do |input,output|
      result,status=Open3.capture2e(mrbc,'-o',output,input)
      raise Unsupported,"core semantic RITE compile failed: #{result}" unless status.success?
     end
     yield File.binread(core_binary) if block_given?
     vm=InitializationVM.new(File.binread(app_binary));vm.install_core(File.binread(core_binary));vm.run_initialization
     image=vm.initialization_image
    end
    image.publish
   end
  end
 end
end
