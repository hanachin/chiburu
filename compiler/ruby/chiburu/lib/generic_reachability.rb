# frozen_string_literal: true
require 'json'
require 'digest'
require_relative 'receiver_facts'
require_relative 'native_values'
require_relative 'generic_class_closure'
module ChiburuPrototype
  # Closed snapshot method-name closure. Unknown receivers include every owner.
  # Dynamic names begin with every saved method; receiver facts may narrow them.
  # Other reflection and unknown instructions retain the full catalog.
  class GenericReachability
    include GenericClassClosure
    SENDS=%w[SEND SEND0 SENDB SSEND SSEND0 SSENDB].freeze
    IMPLICIT={'GETIDX'=>'[]','GETIDX0'=>'[]','SETIDX'=>'[]=','ADD'=>'+','STRCAT'=>'to_s','ADDI'=>'+','ADDILV'=>'+','SUB'=>'-','SUBI'=>'-','SUBILV'=>'-','MUL'=>'*','DIV'=>'/','EQ'=>'==','LT'=>'<','LE'=>'<=','GT'=>'>','GE'=>'>=','BLKCALL'=>'call','ARYSPLAT'=>'to_a','ARYCAT'=>'to_a'}.freeze
    ENUM_DISPATCH=%w[to_enum each to_a entries next next_values peek peek_values].freeze
    ENUM_CALLBACKS=(NativeValues::ENUM_METHODS+%w[__array_enum_step keys values size call default]).uniq.freeze
    NATIVE_CALLBACKS={'__string_try_to_str'=>['to_str'],'__to_str'=>['to_str'],'next'=>['__array_enum_step'],'next_values'=>['__array_enum_step'],'peek'=>['__array_enum_step'],'peek_values'=>['__array_enum_step'],'__array_try_to_ary'=>['to_ary'],'flatten'=>['to_ary','to_int'],'initialize_copy'=>['hash','eql?','to_int'],'__merge'=>['hash','eql?','to_int'],'except'=>['hash','eql?','to_int'],'slice!'=>['hash','eql?','to_int'],'slice'=>['hash','eql?','to_int'],'rehash'=>['hash','eql?','to_int'],'dig'=>['hash','eql?','to_int'],'fetch_values'=>['hash','eql?','to_int'],'fetch'=>['hash','eql?','to_int'],'delete'=>['hash','eql?','to_int'],'__delete'=>['hash','eql?','to_int'],'member?'=>['hash','eql?','to_int'],'include?'=>['hash','eql?','to_int'],'key?'=>['hash','eql?','to_int'],'has_key?'=>['hash','eql?','to_int'],'store'=>['hash','eql?','to_int'],'[]='=>['hash','eql?','to_int'],'respond_to?'=>['respond_to_missing?'],'dup'=>['initialize_dup','initialize_copy'],'clone'=>['initialize_clone','initialize_copy'],'new'=>['initialize','__to_str','__array_initialize_convert','__array_initialize_convert_fill'],'initialize'=>['__array_initialize_convert','__array_initialize_convert_fill'],'join'=>['to_s','inspect'],'*'=>['to_s','inspect'],'inspect'=>['inspect','to_s'],'to_s'=>['inspect','to_s'],'eql?'=>['eql?','==','to_hash','hash','to_int'],'=='=>['==','to_hash','to_ary','hash','eql?','to_int'],'hash'=>['hash','eql?','to_int'],'[]'=>['default','to_hash','to_ary','hash','eql?','to_int'],'__to_int'=>['to_int'],'values_at'=>['default'],'default'=>['call'],'value?'=>['=='],'has_value?'=>['=='],'key'=>['=='],'assoc'=>['eql?'],'rassoc'=>['eql?'],'__except'=>['=='],'to_proc'=>['default']}.tap{|catalog| ENUM_DISPATCH.each{|name|catalog[name]=(catalog.fetch(name,[])+ENUM_CALLBACKS).uniq}; %w[each_pair each_key each_value].each{|name|catalog[name]=%w[keys values size call]}}.merge('<<'=>['call'],'>>'=>['call']).freeze
    DYNAMIC_SENDS=%w[send __send__ public_send].freeze
    REFLECTION=%w[send __send__ public_send method instance_method singleton_method public_method methods singleton_methods instance_methods public_methods private_methods protected_methods public_instance_methods private_instance_methods protected_instance_methods included_modules subclasses attached_object singleton_class? const_get const_set constants remove_const autoload load require eval instance_eval class_eval module_eval instance_exec class_exec module_exec define_method define_singleton_method alias_method remove_method undef_method include prepend extend private protected public module_function attr_reader attr_writer attr_accessor singleton_class enum_for to_proc all_symbols instance_variables class_variables class_variable_defined? class_variable_get class_variable_set remove_class_variable global_variables local_variables __method__ __callee__].freeze
    MUTABLE_WORLD=%w[CLASS MODULE EXEC METHOD DEF TDEF SDEF ALIAS UNDEF SCLASS TCLASS SETCONST SETMCNST].freeze
    attr_reader :manifest
    def self.runtime_digest(root=__dir__)
      paths=Dir[File.join(root,'**/*')].select{|p|File.file?(p) && (%w[.rb .wat].include?(File.extname(p)) || %w[utf8_inspect_ranges.json string_case_tables.json string_succ_tables.json].include?(File.basename(p)))}.sort
      digest=Digest::SHA256.new
      paths.each{|p|digest<<p.delete_prefix(root+'/')<<"\0"<<File.binread(p)<<"\0"}
      digest.hexdigest
    end
    def initialize(snapshot, supported_opcodes:, audit_root: __dir__)
      @audit_root=audit_root;@snapshot=snapshot;@records=snapshot.fetch('ireps').to_h{|r|[r['id'],r]};@supported=supported_opcodes
      @methods=snapshot.fetch('methods');@by_name=@methods.group_by{|name,_|name.split('#',2).last}
    end
    def all(reason)
      @manifest={'retained_ireps'=>@records.keys,'removed_ireps'=>[],'retained_methods'=>@methods.keys,'removed_methods'=>[],'fallback'=>reason,'rule'=>'all saved code retained when the execution target cannot be bounded'}
      @records.keys
    end
    def resolve_entry
      root=@snapshot.fetch('objects').find{|o|o['id']==@snapshot['root_app_id']}
      return unless root && root['kind']=='Instance'
      name=root['class'];seen=[]
      while name && !seen.include?(name)
        key=name+'#call';return @methods[key] if @methods.key?(key)
        seen<<name;parent=@snapshot['classes'].dig(name,'super')
        name=@snapshot['classes'].find{|_,c|c['id']==parent}&.first if parent
        break unless parent
      end
      nil
    end
    def solve
      contract=JSON.parse(File.read(File.join(@audit_root,'generic_reachability_contract.json')))
      return all('runtime/selection contract changed') unless contract['version']==1 && contract['source_sha256']==self.class.runtime_digest(@audit_root) && contract['implicit_dispatch']==IMPLICIT && contract['native_callbacks']==NATIVE_CALLBACKS
      entry=resolve_entry;return all('entry method cannot be resolved') unless entry
      roots=[entry]
      @snapshot['objects'].each do |object|
        descriptor=object['method_value']
        roots << descriptor['irep'] if descriptor && descriptor['irep'].is_a?(Integer) && descriptor['irep']>=0
      end
      @snapshot['objects'].select{|o|o['kind']=='Closure'}.each do |o|
        roots<<o.fetch('irep')
        %w[return_home break_home].each{|home|roots<<o.dig(home,'scope_irep') if o.dig(home,'scope_irep')}
      end
      enum_names=(@records.values.flat_map{|r|r['instructions'].filter_map{|i|r['symbols'][i['args'][1]] if i['op']=='LOADSYM'}}+@snapshot['objects'].filter_map{|o|o['method'] if o['kind']=='Enumerator'}).uniq
      class_bound=class_name_closure(roots.uniq,enum_names) if ENV['CHIBURU_CLASS_CLOSURE']=='on' || @snapshot['pack_format_specialization']
      queue=roots.uniq;reached={};names=[];reflection=[]
      until queue.empty?
        id=queue.shift;next if reached[id]
        next if class_bound && !class_bound[:ids].include?(id)
        r=@records[id];return all('missing referenced RITE record') unless r
        reached[id]=true;queue.concat(r.fetch('children',[]))
        r.fetch('instructions').each do |ins|
          op=ins['op'];return all('unknown reached opcode: '+op) unless @supported.include?(op)
          return all('reached mutable method world: '+op) if MUTABLE_WORLD.include?(op)
          method=if SENDS.include?(op);r['symbols'][ins['args'][1]];else;IMPLICIT[op];end
          if DYNAMIC_SENDS.include?(method)
            queue.concat(@methods.values)
          elsif REFLECTION.include?(method)
            # Name closure includes unrelated owners. First allow receiver
            # facts to remove those owners; any remaining reflection below
            # still requires the complete catalog, including opaque effects.
            reflection<<method
          end
          next unless method
          names<<method
          candidates=[method]+NATIVE_CALLBACKS.fetch(method,[])
          candidates |= enum_names & @by_name.keys if ENUM_DISPATCH.include?(method)
          candidates.each{|n|queue.concat((@by_name[n]||[]).map(&:last))}
        end
      end
      retained=@records.keys.select{|id|reached[id]}
      if ENV['CHIBURU_RECEIVER_FACTS']!='off'
        # Previously reflection stopped selection immediately. Bound the new
        # optional proof work; an incomplete proof preserves the baseline.
        budget=Integer(ENV.fetch('CHIBURU_REACHABILITY_STEPS','4096'))
        refinement=ReceiverFacts.new(@snapshot,retained,entry,step_budget: reflection.empty? && (names & ENUM_DISPATCH).empty? ? nil : budget);retained=refinement.refine(roots.uniq)
        return all('unbounded custom Enumerator target') if refinement.manifest['fallback']=='receiver reachability escaped baseline'
      end
      # HASH inserts keys through vm_hash_set_at: hash/eql? are Ruby callbacks.
      # Until their call effects are modeled, trim only proven native scalar keys.
      retained.each do |id|
        r=@records.fetch(id)
        r['instructions'].each do |ins|
          return all('unbounded Hash merge key callbacks') if ins['op']=='HASHCAT' || (ins['op']=='HASHADD' && ins['args'][1]>0)
          next unless ins['op']=='HASH' && ins['args'][1]>0
          return all('unbounded Hash literal key callbacks') unless refinement&.manifest&.dig('fixed_point','converged')
          flow=refinement.manifest.dig('fact_flow','methods') || {}
          method=flow[id] || flow[id.to_s] || {}
          states=method['pc_facts'] || {};state=states[ins['pc']] || states[ins['pc'].to_s] || {}
          ins['args'][1].times do |i|
            reg=ins['args'][0]+i*2;fact=state[reg] || state[reg.to_s]
            safe=fact && fact['state']=='known' && fact['complete'] && !fact.fetch('values',[]).empty? && fact['values'].all? do |value|
              name=value['class']
              %w[String Symbol Integer Float NilClass TrueClass FalseClass].include?(name) &&
                %w[hash eql?].all?{|selector|refinement.lookup(name,selector).nil?}
            end
            return all('unbounded Hash literal key callbacks') unless safe
          end
        end
      end
      # vm_send converts non-Proc &blocks through arbitrary to_proc. Keep
      # the complete method world until that callback is modeled by the proof.
      if refinement && refinement.manifest['fixed_point']&.fetch('converged',false)
        unsafe=refinement.manifest.fetch('sites',[]).any? do |site|
          block=site['block_fact']
          block && (block['state']!='known' || block.fetch('values',[]).any?{|v|!%w[NilClass FalseClass Proc].include?(v['class'])})
        end
        return all('unbounded block conversion callback') if unsafe
      end
      unless reflection.empty?
        remaining=retained.flat_map do |id|
          r=@records.fetch(id)
          r.fetch('instructions').filter_map do |ins|
            method=r['symbols'][ins['args'][1]] if SENDS.include?(ins['op'])
            method if REFLECTION.include?(method) && !DYNAMIC_SENDS.include?(method)
          end
        end.uniq
        unless remaining.empty?
          result=all('dynamic method names: '+remaining.join(', '))
          @manifest['reflection_refinement']={'work_budget'=>budget,'converged'=>refinement&.manifest&.dig('fixed_point','converged'),'fallback'=>refinement&.manifest&.fetch('fallback',nil)}
          return result
        end
      end
      kept=@methods.select{|_,id|retained.include?(id)}.keys
      @manifest={'receiver_facts'=>refinement&.manifest,'discarded_reflection_names'=>reflection.uniq,'roots'=>roots.uniq,'called_names'=>names.uniq,'retained_ireps'=>retained,'removed_ireps'=>@records.keys-retained,'retained_methods'=>kept,'removed_methods'=>@methods.keys-kept,'fallback'=>nil,'rule'=>'root call and every saved Closure/home scope; static names include all owners and inherited methods; every child retained; dynamic names initially include all methods then receiver facts may narrow; reached reflection/unknown instructions retain all saved code'}
      retained
    end
  end
end
