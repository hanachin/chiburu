# frozen_string_literal: true
module ChiburuPrototype
  # Definitions with this prefix exist only while installing trusted core code.
  # Public aliases share their IREP; application method tables never receive them.
  module CoreFixedBindings
    PREFIX='__core_ruby_'
    def self.link!(records,definitions)
      records.each do |r|
        symbol_keys=r.key?(:instructions)
        key=->(s){symbol_keys ? s.to_sym : s}
        r.fetch(key.call('instructions')).each do |i|
          next unless %w[SEND SEND0 SSEND SSEND0 SENDB SSENDB].include?(i[key.call('op')])
          name=r[key.call('symbols')][i[key.call('args')][1]]
          next unless name.start_with?(PREFIX)
          raise Unsupported,'fixed core calls currently require positional arguments without a block' if i[key.call('op')].end_with?('B') || (!i[key.call('op')].end_with?('0') && i[key.call('args')][2]>14)
          target=definitions.fetch(name){raise Unsupported,"unbound core definition #{name}"}
          i[key.call('core_fixed')]=target.dup
        end
      end
    end
    def self.analysis_snapshot(snapshot)
      return snapshot if snapshot.fetch('core_fixed_definitions',{}).empty?
      copy=Marshal.load(Marshal.dump(snapshot))
      copy['ireps'].each do |r|
        r['instructions'].each do |i|
          next unless (target=i['core_fixed'])
          name="\0fixed:#{target['id']}"
          r['symbols'] << name
          i['args'][1]=r['symbols'].length-1
          copy['methods'][target['owner']+'#'+name]=target['id']
        end
      end
      copy
    end
    def self.aot_closure!(copy,admitted)
      active=copy['methods'].values+admitted.values
      keep={};pending=active.dup
      until pending.empty?
        id=pending.pop;next if keep[id];keep[id]=true
        r=copy['ireps'].fetch(id);pending.concat(r.fetch('children',[]))
        r['instructions'].each do |i|
          next unless (target=i['core_fixed'])
          owner=target['owner'];callee=target['id'];name="\0fixed:#{callee}"
          r['symbols'] << name;i['args'][1]=r['symbols'].length-1
          admitted[owner+'#'+name]=callee
          pending << callee
        end
      end
      keep
    end
  end
end
