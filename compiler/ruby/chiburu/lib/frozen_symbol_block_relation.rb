# frozen_string_literal: true
require 'digest'
require_relative 'native_class_equality_guard'
require_relative 'rbs_type_contracts'
module ChiburuPrototype
  # A source-checked, nonescaping Array map/collect relation. Only the small
  # supported return projection is interpreted; any extra instruction fails
  # closed. No contract may invent a receiver type or a selector value.
  class FrozenSymbolBlockRelation
    MAX_NAMES=64
    CONSUMER_SHA={'collect'=>'0b0130d00f82203001d67556bd2358c65352d0f22d218dd1efdee025384872f2',
      'map'=>'6b1e3350382459496d7f3810bc6cc27f3d83a913248cd29a1cb80558d55fa70e'}.freeze
    def initialize(snapshot, type_contracts: RbsTypeContracts.builtin)
      @types=type_contracts
      @s=snapshot; @classes=@s.fetch('classes'); @records=@s.fetch('ireps').to_h { |r| [r['id'],r] }
      @objects=@s.fetch('objects').to_h { |o| [o['id'],o] }
      @symbols=@s.fetch('symbols').to_h { |r| [r['id'],r['name']] }
      @receiver=ReceiverDispatchContext.new(@s); @classref=ClassRefDispatchContext.new(@s)
      @cfg=CallableBodyClosure.new(@s)
      @constants=ConstructorReceiverFlow.new(@s)
      @native_class=NativeClassEqualityGuard.new(@s)
      @cache={}
      @valid_initialization=true
    rescue StandardError
      @valid_initialization=false
    end
    def prove(record:, self_context:, runtime_bound:, constants_stable:, world_epoch:)
      return unless @valid_initialization && runtime_bound == true && constants_stable == true && declaration_valid?
      return unless @receiver.metadata_complete? && @classref.metadata_complete? &&
        @objects.length == @s['objects'].length && @symbols.length == @s['symbols'].length
      return unless self_context.is_a?(ReceiverDispatchContext::Bound)
      key=[record['id'],self_context.signature,world_epoch]
      return @cache[key] if @cache.key?(key)
      @cache[key]=nil
      return unless record['catch_handlers'] == [] && record['children'].is_a?(Array) && record['children'].one?
      return unless @cfg.analyze_record(record).complete?
      ops=record['instructions']; return unless ops.is_a?(Array) && ops.length == 5
      enter,read,block,call,ret=ops
      base=read.dig('args',0)
      return unless base.is_a?(Integer) && enter.values_at('op','args') == ['ENTER',[0]] &&
        base >= record.fetch('nlocals') && read['op'] == 'SSEND0' && read['args'].length == 2 &&
        block.values_at('op','args') == ['BLOCK',[base+1,0]] &&
        call['op'] == 'SENDB' && call['args'] == [base,call.dig('args',1),0] &&
        ret.values_at('op','args') == ['RETURN',[base]]
      return unless [read,call].none? { |i| i.key?('core_operation') || i.key?('core_fixed') }
      getter=selector(record,read); consumer=selector(record,call)
      return unless getter.is_a?(String) && CONSUMER_SHA.key?(consumer) &&
        @types.array_map_relation?(consumer) && consumer_valid?(consumer) && native_index_loop? && sealed_proc_call?
      return unless @native_class.send(:native_predicate?,self_context)
      classes=NativeSelfClassResult.classrefs(snapshot:@s,context:self_context,
        receiver_dispatch:@receiver,runtime_bound:true)
      return unless classes && !classes.empty?
      owners=@receiver.possible_lookup_owners(self_context)
      targets=methods_for(owners,getter); return unless targets && !targets.empty?
      constants=[]
      targets.each do |target|
        projected=project_instance_getter(@records[target]); return unless projected
        class_owners=@classref.possible_lookup_owners(ConstructorReceiverFlow::Fact.exact_classrefs(classes),
          direct_static_new_site:true,strict_host_gate:true,semantic_pins_current:true,
          world_epoch_current:true,owner_refinement_enabled:true)
        delegates=methods_for(class_owners,projected); return unless delegates && !delegates.empty?
        delegates.each do |id|
          constant=project_class_getter(@records[id]); return unless constant
          constants << constant
        end
      end
      # Keep all ancestry candidates, including values an exact runtime lookup
      # might shadow. The union is conservative and preserves inherited arrays.
      arrays=[]
      classes.each do |klass|
        chain=@constants.send(:constant_ancestors,klass); return unless chain
        constants.uniq.each do |constant|
          search=([klass]+chain).uniq
          return if @constants.send(:autoload_may_resolve?,search,constant)
          return if @classes.key?(constant) || @s.fetch('scalar_constants',{}).key?(constant)
          values=search.filter_map { |owner| @classes.fetch(owner).fetch('constants',{})[constant] }
          return if values.empty?
          values.each do |value|
            return unless value.is_a?(Hash) && value.keys == ['ref']
            array=@objects[value['ref']]
            return unless array && array['kind'] == 'Array' && array['frozen'] == true &&
              !array.key?('singleton_class') && !array.key?('singleton_methods') &&
              (!array.key?('class') || array['class'] == 'Array') && array['elements'].is_a?(Array)
            arrays << array
          end
        end
      end
      names=[]
      arrays.uniq.each do |array|
        array['elements'].each do |element|
          return unless element.is_a?(Hash) && element.keys == ['symbol']
          name=@symbols[element['symbol']]
          return unless name.is_a?(String) && !name.empty? && name.valid_encoding?
          names << name
        end
      end
      names=names.uniq.sort
      return if names.empty? || names.length > MAX_NAMES
      @cache[key]={'child_irep'=>record['children'][0],'block_pc'=>block['pc'],
        'consumer_pc'=>call['pc'],'consumer'=>consumer,'selector_names'=>names,
        'array_ids'=>arrays.map { |r| r['id'] }.uniq.sort,
        'world_epoch'=>world_epoch,'self_context'=>self_context,
        'proof'=>{'relation'=>'frozen_symbol_array_yield','non_escaping'=>true,
          'lexical_self_preserved'=>true,'selector_count'=>names.length,
          'consumer_body_sha256'=>CONSUMER_SHA[consumer],'type_sources'=>@types.sources,
          'selection_authorized'=>false,'retention_authorized'=>false}}
    rescue StandardError, SystemStackError
      nil
    end
    private
    def declaration_valid?
      d=JSON.parse(File.read(File.join(__dir__,'typed_block_relations.json')))
      d == {'schema'=>'typed-block-relations-v2','producer'=>'zero_arg_self_class_constant_return',
        'array'=>'saved_frozen_array_of_symbols','block'=>'direct_non_escaping',
        'self'=>'lexical',
        'consumers'=>CONSUMER_SHA.to_h { |name,sha| [name,{'mapping'=>"Array##{name}",'body_sha256'=>sha}] }}
    end
    def selector(record,ins) = record.fetch('symbols',[])[ins.dig('args',1)]
    def simple(record,ops)
      record && @cfg.analyze_record(record).complete? && record['catch_handlers'] == [] && record['children'] == [] &&
        record['instructions'].map { |i| i['op'] } == ops &&
        record['instructions'].none? { |i| i.key?('core_operation') || i.key?('core_fixed') }
    end
    def project_instance_getter(r)
      return unless simple(r,%w[ENTER SSEND0 SEND0 RETURN])
      e,a,b,ret=r['instructions']; reg=a.dig('args',0)
      return unless e['args'] == [0] && a['args'].length == 2 && selector(r,a) == 'class' &&
        b['args'].length == 2 && b['args'][0] == reg && ret['args'] == [reg]
      selector(r,b)
    end
    def project_class_getter(r)
      return unless simple(r,%w[ENTER LOADSELF GETMCNST RETURN])
      e,a,b,ret=r['instructions']; reg=a.dig('args',0)
      return unless e['args'] == [0] && a['args'].length == 1 && b['args'][0] == reg && ret['args'] == [reg]
      r.fetch('symbols',[])[b.dig('args',1)]
    end
    def methods_for(owners,name)
      return unless owners.is_a?(Set) && name.is_a?(String)
      result=[]
      %w[methods core_methods].each do |field|
        table=@s[field]; return unless table.is_a?(Hash)
        table.each do |mapping,id|
          owner,sel=mapping.split('#',2); next unless sel == name
          return unless @classes.key?(owner)
          next unless owners.include?(owner)
          return unless id.is_a?(Integer) && @records.key?(id)
          result << id
        end
      end
      return unless metadata_clean?(owners,name)
      result.uniq
    end
    def metadata_clean?(owners,name)
      # A saved closure can change the lexical environment, even when its
      # bytecode looks like a trivial getter. Do not inherit a bare-IREP
      # projection for a method carrying a closure descriptor.
      closures=@s.fetch('method_closures',{}); return false unless closures.is_a?(Hash)
      return false if closures.keys.any? do |m|
        !m.is_a?(String) || !m.include?('#')
      end
      return false if closures.keys.any? do |m|
        owner,sel=m.split('#',2)
        sel == name && (!@classes.key?(owner) || owners.include?(owner))
      end
      aliases=@s.fetch('method_native_aliases',{}); return false unless aliases.is_a?(Hash)
      return false if aliases.keys.any? { |m| owner,sel=m.split('#',2); sel == name && (!@classes.key?(owner) || owners.include?(owner)) }
      visibility=@s.fetch('method_visibility',{}); return false unless visibility.is_a?(Hash)
      return false if visibility.any? { |m,v| owner,sel=m.split('#',2); sel == name && owners.include?(owner) && v != 'public' }
      owners.all? do |owner|
        %w[undefined_methods removed_native_methods native_methods].all? do |field|
          value=@classes.fetch(owner).fetch(field,[])
          value.is_a?(Array) && value.all? { |s| s.is_a?(String) } && !value.include?(name)
        end
      end
    end
    # The pinned Array loop invokes its callback through the native Proc
    # contract. A program-defined Proc#call, alias, undef or prepended module
    # invalidates the non-escaping yield proof. Inspect the complete lookup
    # ancestry rather than only Proc's own method table.
    def sealed_proc_call?
      proc_class=@classes['Proc']
      return false unless proc_class.is_a?(Hash) && proc_class['builtin']==true &&
        proc_class['module']!=true && proc_class.fetch('prepends',[])==[]
      owners=@constants.send(:constant_ancestors,'Proc')
      return false unless owners.is_a?(Array) && !owners.empty? && owners.include?('Proc')
      owners.each do |owner|
        row=@classes[owner]
        return false unless row.is_a?(Hash) && row.fetch('prepends',[])==[]
        %w[undefined_methods removed_native_methods native_methods].each do |field|
          entries=row.fetch(field,[])
          return false unless entries.is_a?(Array) && entries.all? { |v| v.is_a?(String) } &&
            !entries.include?('call')
        end
      end
      %w[methods core_methods method_native_aliases method_visibility
         method_definition_names method_closures].each do |field|
        table=@s.fetch(field,{})
        return false unless table.is_a?(Hash)
        return false if table.any? do |mapping, definition|
          return false unless mapping.is_a?(String) && mapping.include?('#')
          owner,name=mapping.split('#',2)
          # Aliases whose original definition is `call` also need a proof of
          # their dispatch behavior. In this bounded contract, reject them.
          owners.include?(owner) && (name == 'call' ||
            (field == 'method_definition_names' && definition == 'call'))
        end
      end
      true
    rescue StandardError, SystemStackError
      false
    end
    # The sealed loop starts with Integer 0 and advances by native +1. A
    # user-defined arithmetic operation could change the index or continue
    # past the frozen array and yield nil, so it cannot borrow this relation.
    def native_index_loop?
      row=@classes['Integer']
      return false unless row.is_a?(Hash) && row['builtin']==true && row.fetch('prepends',[])==[]
      %w[methods core_methods method_native_aliases].each do |field|
        table=@s.fetch(field,{})
        return false unless table.is_a?(Hash)
        return false if table.keys.any? { |m| ['Integer#+','Integer#<'].include?(m) }
      end
      return false unless %w[undefined_methods removed_native_methods].all? do |field|
        values=row.fetch(field,[])
        values.is_a?(Array) && values.all? { |v| v.is_a?(String) } && (values & ['+','<']).empty?
      end
      visibility=@s.fetch('method_visibility',{})
      visibility.is_a?(Hash) && ['Integer#+','Integer#<'].all? do |mapping|
        !visibility.key?(mapping) || visibility[mapping]=='public'
      end
    end
    def consumer_valid?(name)
      array=@classes['Array']
      return false unless array.is_a?(Hash) && array['builtin']==true &&
        array['module']!=true && array.fetch('prepends',[])==[]
      id=@s.fetch('core_methods',{})["Array##{name}"]
      r=@records[id]; return false unless r
      rows=[r['nlocals'],r['nregs'],r['ilen'],r['instructions'].map { |i| [i['pc'],i['op'],i['args'],i['core_operation']] },r['symbols'],r['children'],r['catch_handlers']]
      return false unless Digest::SHA256.hexdigest(JSON.generate(rows)) == CONSUMER_SHA[name]
      owners=@constants.send(:constant_ancestors,'Array')&.to_set
      return false unless owners && metadata_clean?(owners,name)
      # An exact saved Array has no attached singleton. Reject app definitions
      # or prepends rather than borrowing the core body's no-escape proof.
      @s.fetch('methods',{}).none? do |mapping,target|
        owner,sel=mapping.split('#',2)
        sel == name && (!@classes.key?(owner) || owners.include?(owner)) &&
          target != @s.fetch('core_methods',{})[mapping]
      end
    end
  end
end
