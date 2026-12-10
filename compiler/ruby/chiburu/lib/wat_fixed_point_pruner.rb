# frozen_string_literal: true
require_relative 'wat_feature_pruner'
require_relative 'wat_domain_pruner'
module ChiburuPrototype
  # Both passes only remove code or simplify expressions. Recompute selector
  # domains after callers disappear; stop when the canonical WAT is unchanged.
  class WatFixedPointPruner
    attr_reader :manifest
    def initialize(functions:, parameter: '$op')
      @functions=functions;@parameter=parameter
    end
    def prune(wat)
      removed=[];rounds=[];domain_pruner=WatDomainPruner.new
      loop do
        before=wat
        first=WatFeaturePruner.new;wat=first.prune(wat)
        removed |= first.manifest['removed_functions']
        domains={}
        @functions.each do |function,names|
          values=domain_pruner.call_domain(wat,function)
          domains[function]=values&.map{|id|names.key(id)&.to_s || raise(ArgumentError,"unknown selector #{function}: #{id}")}
          wat=domain_pruner.prune(wat,function,@parameter,values) if values && !values.empty?
        end
        last=WatFeaturePruner.new;wat=last.prune(wat)
        removed |= last.manifest['removed_functions']
        stable=wat==before
        rounds << {'round'=>rounds.length+1,'shared_function_domains'=>domains,'removed_functions'=>removed.dup,'changed'=>!stable}
        next unless stable
        @manifest=last.manifest.merge('removed_functions'=>removed,'shared_function_domains'=>domains,
          'fixed_point'=>{'converged'=>true,'rounds'=>rounds.length,'history'=>rounds})
        return wat
      end
    end
  end
end
