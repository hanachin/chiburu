# frozen_string_literal: true
require_relative 'mruby_probe'

module Chiburu
  # Same source assertions and RITE, changing only the two allocation limits.
  class ArrayCapacity
    STAGES = [[32,256],[64,256],[128,256],[256,256],
              [64,2048],[128,2048],[256,2048],[256,4096]].freeze
    def initialize(root) = @root = root
    def check_boundaries(objects, elements)
      dir = File.join(@root,'.build/mruby-probes')
      wasm = File.join(dir,'probe.wasm')
      rows = []
      if objects >= 128 && elements >= 512
        bytecode = File.join(dir,'array-graphs.mrb')
        raise 'graph compile failed' unless system(ENV.fetch('MRBC'),'-o',bytecode,File.join(@root,'tests/capacity/array-graphs.rb'))
        raise 'graph reference failed' unless system(ENV.fetch('MRUBY'),bytecode)
        rows << {file:'array-graphs',bytecode:bytecode}
      end
      if elements >= objects*4
        source = File.join(dir,'array-limit.rb')
        File.write(source,"i=0\nwhile i<#{objects+1}\n a=[]\n i+=1\nend\nputs 'CHIBURU_PROBE_PASS'\n")
        bytecode = File.join(dir,'array-limit.mrb')
        raise 'limit compile failed' unless system(ENV.fetch('MRBC'),'-o',bytecode,source)
        rows << {file:'array-limit',bytecode:bytecode}
      end
      manifest = File.join(dir,'capacity-checks.json')
      File.write(manifest,JSON.generate(rows))
      raise 'capacity check failed' unless system(ENV.fetch('NODE','node'),File.join(@root,'lib/chiburu/probe-runner.mjs'),wasm,manifest)
      results = JSON.parse(File.read(manifest))
      results.each do |row|
        valid = row['file']=='array-graphs' ? row['status']=='passed' : row['status']=='vm_error' && row['detail'].start_with?('VM 45:') && row['array_objects']==objects
        raise "capacity boundary regression: #{row}" unless valid
      end
      results.map { |row| row.reject { |key,_| key=='bytecode' } }
    end
    def run
      previous = ENV.values_at('CHIBURU_MAX_ARRAYS','CHIBURU_ARRAY_ELEMS')
      stages = []
      baseline = nil
      STAGES.each do |objects,elements|
        ENV['CHIBURU_MAX_ARRAYS'] = objects.to_s
        ENV['CHIBURU_ARRAY_ELEMS'] = elements.to_s
        MrubyProbe.new(@root).run
        report = JSON.parse(File.read(File.join(@root,'results/mruby-probes.json')))
        cases = report.fetch('cases')
        passed = cases.select { |c| c['status']=='passed' }.map { |c| [c['file'],c['line']] }
        baseline ||= passed
        groups = %w[hash.rb array.rb string.rb].to_h do |file|
          rows = cases.select { |c| c['file']==file }
          [file,{observed: rows.size, counts: rows.group_by { |c| c['status'] }.transform_values(&:size),
                 cases: rows.map { |c| c.slice('line','status','detail','array_objects','array_elements') }}]
        end
        stage = {objects: objects,elements: elements, stack_bytes: VMConfig.settings.fetch(:stack_bytes),
                 wasm_bytes: File.size(File.join(@root,'.build/mruby-probes/probe.wasm')),
                 counts: report['counts'], lost_passes: baseline-passed, groups: groups,
                 boundary_checks: check_boundaries(objects,elements)}
        stages << stage
        output = {scope: 'Fixed allocation capacity experiment; no GC; scalar multiword bitsets',
                  stages: stages}
        Chiburu.write(File.join(@root,'results/array-capacity.json'),JSON.pretty_generate(output)+"\n")
        puts "CAPACITY #{objects}/#{elements}: #{report['counts']} wasm=#{stage[:wasm_bytes]} lost=#{stage[:lost_passes].size}"
        $stdout.flush
      end
    ensure
      ENV['CHIBURU_MAX_ARRAYS'], ENV['CHIBURU_ARRAY_ELEMS'] = previous
    end
  end
end
