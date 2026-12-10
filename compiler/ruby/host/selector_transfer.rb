# frozen_string_literal: true
module ChiburuWIT
  # Relational boundary proof: a freshly analyzed predecessor is an
  # overapproximation only if the WIT transformation adds no Ruby reentry,
  # preserves every direct reentry operand and supplies no callable values.
  # Release binds this check to the exact generator, sources and typed output.
  class SelectorTransfer
    class Rejected < StandardError; end
    attr_reader :report
    def self.edge_inventory(report, raw_owner: nil)
      report.fetch('native_edges').each_with_object(Hash.new(0)) do |row,out|
        next if row['classification']=='direct_irep_reentry' # Exact operands checked by Release.
        identity=%w[owner callee classification subtype selector_role].map{|k|row[k]}
        identity[0]='$equivalent_raw_entry' if raw_owner && identity[0]==raw_owner
        names=Array(row['selector_superset_names']).uniq.sort
        identity << row['selector_expression'] unless row['classification']=='finite_selector_superset'
        # Count each possible selector separately. Pruning can narrow a finite
        # set without introducing a call edge. Preserve owner, callee, role,
        # classification, expression (for lookups), and per-selector counts.
        # Empty/unknown sets remain an exact, distinct obligation.
        selectors=names.empty? ? [nil] : names
        selectors.each { |name| out[JSON.generate(identity+[name])]+=1 }
      end
    end
    def initialize(candidate, predecessor, current, assembly)
      raise Rejected,'incomplete selector closure' unless candidate['complete']==true && candidate['execution_selector_closure_complete']==true && candidate['fallback'].nil?
      roots=candidate.fetch('roots').select{|r|r['reason']=='root application call entry'}
      raise Rejected,'entry argument is refined by predecessor ABI' unless roots.length==1 && roots[0].dig('first_argument_context','present').to_s=='top'
      # The predecessor HostEntryAssembly and WireIR both rename the same raw
      # entry. Release independently checks its complete typed function body.
      before=self.class.edge_inventory(predecessor,raw_owner:'$hce_raw_app_call')
      extra=self.class.edge_inventory(current,raw_owner:'$wit_raw_app').reject{|key,count|count<=before.fetch(key,0)}
      raise Rejected,'WIT adds native Ruby selector edges: '+extra.keys.join(', ') unless extra.empty?
      functions=assembly.definitions.grep(IR::Function).to_h{|f|[f.id,f]}
      starts=functions.keys.select{|name|name.start_with?('wit_codec_') || name.match?(/\Awit_(?:app_|regexp_).*_guest\z/)}
      starts |= functions.keys.select{|name|name.start_with?('wit_') && name.end_with?('_guest')}
      reached={};queue=starts.dup
      until queue.empty?
        name=queue.shift;next if reached[name];reached[name]=true
        f=functions.fetch(name)
        next if f.import
        f.each_instruction do |ins|
          raise Rejected,'codec indirect call' if %i[call_indirect return_call_indirect].include?(ins.op)
          ins.arguments.grep(IR::Ref).each{|ref|queue << ref.id if ref.kind==:function}
        end
      end
      callback_owners=current.fetch('native_edges').select{|row|reached[row['owner']] || reached[row['owner'].to_s.delete_prefix('$')]}
      raise Rejected,'typed codec reaches Ruby callback' unless callback_owners.empty?
      forbidden=reached.keys.grep(/\A(?:vm_send|vm_aot_|vm_exec|vm_resume|vm_object_(?:call|exec|hook))/)
      raise Rejected,'typed codec reaches Ruby dispatcher' unless forbidden.empty?
      @report={'version'=>'wit-selector-boundary-transfer-v1','complete'=>true,
        'fresh_predecessor_candidate'=>true,'entry_argument'=>'TOP; no Hash assumption',
        'new_native_ruby_edges'=>0,'codec_ruby_reentry'=>false,
        'raw_entry_rename'=>'hce_raw_app_call -> wit_raw_app; exact typed body checked by Release',
        'codec_call_closure'=>reached.keys.sort,
        'heap_contract'=>'fresh scalar/String/Array/Hash only; no callable/class/frame decoding',
        'method_metadata_policy'=>'unchanged; body selection only',
        'boundary_contract'=>'typed-buffer-core-v2, one-shot, no callable input',
        'predecessor_contract'=>'host_call_json_env (not relabelled as WIT)'}
    end
  end
end
