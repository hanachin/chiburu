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
  module GuestFixedBindings
    def install_core(bytes)
      super
      definitions={}
      @installed_core_methods.each do |name,id|
        owner,selector=name.split('#',2)
        next unless selector.start_with?(CoreFixedBindings::PREFIX)
        raise Unsupported,'duplicate internal selector' if definitions.key?(selector)
        definitions[selector]={'id'=>id,'owner'=>owner,'name'=>selector}
      end
      @core_fixed_definitions=definitions
      core_ids={};pending=@installed_core_roots.dup
      until pending.empty?
        id=pending.pop;next if core_ids[id];core_ids[id]=true
        pending.concat(@rite.records.fetch(id)[:children])
      end
      CoreFixedBindings.link!(@rite.records.select{|r|core_ids[r[:id]]},definitions)
      @methods.delete_if{|name,_|name.split('#',2).last.start_with?(CoreFixedBindings::PREFIX)}
      @installed_core_methods.delete_if{|name,_|name.split('#',2).last.start_with?(CoreFixedBindings::PREFIX)}
      self
    end
    def dispatch(receiver,name,args,record,ins,block:nil,keywords:[])
      target=ins && ins[:core_fixed]
      unless target && name==target['name']
        if @core_fixed_definitions&.key?(name) || CoreOperations::CATALOG.key?(name)
          object=core_object(receiver)
          owner=object && object['singleton_class'] || core_class(receiver)
          present=definition_ancestors(owner).any?{|ancestor|@methods.key?(ancestor+'#'+name) || @method_native_aliases.key?(ancestor+'#'+name)}
          unless present
            hook=lookup_instance_method(owner,'method_missing')
            return execute(hook,receiver,[intern_symbol(name),*args],block:block,keywords:keywords) if hook
            core_error('NoMethodError',"undefined method '#{name}'")
          end
        end
        return super
      end
      core_error('TypeError','fixed core receiver mismatch') unless definition_ancestors(core_class(receiver)).include?(target['owner'])
      execute(target['id'],receiver,args,block:block,keywords:keywords)
    end
    def snapshot
      super.tap{|data|data['core_fixed_definitions']=@core_fixed_definitions if @core_fixed_definitions && !@core_fixed_definitions.empty?}
    end
  end
  GuestVM.prepend(GuestFixedBindings)
end
