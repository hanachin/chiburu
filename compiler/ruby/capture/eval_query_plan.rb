# frozen_string_literal: true
require 'digest'
require_relative 'program'

module ChiburuPrototype
  module RubyIR
    # Analysis adapter for initialized eval source whose explicit filename is
    # also a static source file. Admit only independently registered eval
    # manifests belonging to the exact IREP subtree. Keep the original guard.
    module EvalQueryPlan
      def self.apply(program)
        snapshot=program.snapshot
        loader=snapshot.fetch('source_loader')
        calls=loader.fetch('plan').fetch('callsites')
        records=snapshot.fetch('ireps').to_h{|r|[r.fetch('id'),r]}
        units=Array(snapshot['initialization_eval_units'])
        static_roots=loader.fetch('source_roots').values+[loader.fetch('entry_root')]
        subtrees={}
        visit=lambda do |id,active=[]|
          raise Invalid,'eval IREP cycle or absent record' if active.include?(id)||!records.key?(id)
          [id]+records[id].fetch('children').flat_map{|child|visit.call(child,active+[id])}
        end
        additions=[]
        Array(loader['query_sites']).each do |site|
          row=site.reject{|key,_|%w[irep pc].include?(key)}
          next if calls.include?(row)
          raise Invalid,'unregistered eval query kind' unless row['kind']=='defined_method_call'
          token=Digest::SHA256.hexdigest("#{row.fetch('source_path')}:#{row.fetch('start_offset')}:#{row.fetch('method')}")[0,12]
          raise Invalid,'eval query token mismatch' unless row['token']==token
          matching=units.select do |unit|
            next false unless File.expand_path(unit.fetch('filename'))==row['source_path'] &&
              unit.fetch('defined_constant_lowerings',[]).include?(row)
            next false if static_roots.include?(unit.fetch('root_irep'))
            next false unless loader.fetch('record_paths')[unit.fetch('root_irep').to_s]==row['source_path']
            ids=(subtrees[unit.fetch('root_irep')] ||= visit.call(unit.fetch('root_irep')))
            ids.include?(site.fetch('irep'))
          end
          raise Invalid,'eval query provenance is missing or ambiguous' unless matching.length==1
          raise Invalid,'eval record path mismatch' unless loader.fetch('record_paths')[site.fetch('irep').to_s]==row['source_path']
          additions << row unless additions.include?(row)
        end
        return program if additions.empty?
        updated=loader.merge('plan'=>loader.fetch('plan').merge('callsites'=>calls+additions))
        program.revise(snapshot_changes:{'source_loader'=>updated})
      end
    end
  end
end
