# frozen_string_literal: true
require 'digest'
require_relative 'fact_effects'
module ChiburuPrototype
  # Only the native send branch is empty. Ruby overrides, missing hooks,
  # block conversion and the ArgumentError result remain execution obligations.
  module NativeEmptySendTarget
    module_function
    def assess(source_profile:,compiler_bound:,emission_chain_bound:,producer_bound:)
      conditions={'compiler_bound'=>compiler_bound==true,
        'emission_chain_bound'=>emission_chain_bound==true,'producer_bound'=>producer_bound==true,
        'source_profile'=>FactEffects.valid_source_profile?(source_profile)}
      sources=%w[lib/generic_generator.rb lib/vm_object_parity.rb lib/vm_exception_ext.wat]
      conditions['native_arity_sources']=sources.all? do |name|
        path=File.expand_path("../#{name}",__dir__)
        File.file?(path) && Digest::SHA256.file(path).hexdigest==FactEffects::SOURCE_PINS[name]
      end
      {'enabled'=>conditions.values.all?,'conditions'=>conditions,
        'rule'=>'native send/__send__/public_send raises ArgumentError before target lookup when positional count is zero',
        'scope'=>'native dynamic target only; operation overrides and exception paths retained',
        'selection_authorized'=>false,'retention_authorized'=>false}
    rescue StandardError
      {'enabled'=>false,'selection_authorized'=>false,'retention_authorized'=>false}
    end
  end
end
