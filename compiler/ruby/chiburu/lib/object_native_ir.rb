# frozen_string_literal: true
require_relative 'native_folded_recipe_ir'

module ChiburuPrototype
  # Snapshot-dependent OBJECT bindings for the folded structural recipe.
  # This module accepts facts and typed node records; it never reads WAT.
  module ObjectNativeIR
    module_function
    IR = ModuleIR::NativeFoldedRecipeIR
    TEMPLATE_PATH = File.expand_path('vm_object_parity.folded-ir.json', __dir__).freeze
    RECIPE = IR::Template.load(TEMPLATE_PATH)
    RECIPE_DOCUMENT = JSON.parse(File.binread(TEMPLATE_PATH)).freeze
    BINDING_KEYS = RECIPE_DOCUMENT.fetch('binding_keys').freeze
    BINDING_PLAN = RECIPE_DOCUMENT.fetch('binding_plan').freeze

    def node(op, arguments: [], children: [], bodies: [], results: [])
      {'op'=>op.to_s,'arguments'=>arguments,'children'=>children,'bodies'=>bodies,'results'=>results}
    end
    def lit(type, value) = node("#{type}_const", arguments:[Integer(value)])
    def get(name) = node('local_get', arguments:[name.to_s])
    def bin(op, left, right) = node(op, children:[left,right])
    def call(name, *arguments) = node('call', arguments:[name.to_s], children:arguments)
    def return_node(expression) = node('return', children:[expression])
    def if_node(condition, body) = node('if', children:[condition], bodies:[body])
    def eq_local(name, value) = bin(:i32_eq, get(name), lit(:i32, value))
    def load(op, address, offset=0, alignment=4) = node(op, arguments:[offset,alignment], children:[address])
    def set_local(name, expression) = node('local_set', arguments:[name.to_s], children:[expression])
    def push_return_i32(value) = [return_node(lit(:i32,value))]
    def push_return_i64(value) = [return_node(lit(:i64,value))]

    def class_parent_sequences(generator)
      generator.instance_variable_get(:@snapshot).fetch('classes').values.map do |klass|
        if_node(eq_local('class', klass.fetch('id')), push_return_i32(klass['super'] || 0))
      end.then { |body| {'object_saved_parent'=>body} }
    end

    def class_flag_sequences(generator)
      generator.instance_variable_get(:@snapshot).fetch('classes').map do |name, klass|
        flags=(klass['module'] ? 1 : 0) | ((name.start_with?('SingletonClass:') || klass['singleton_of']) ? 2 : 0)
        if_node(eq_local('class',klass.fetch('id')),push_return_i32(flags))
      end.then { |body| {'object_saved_class_flags'=>body} }
    end

    def class_name_sequences(generator)
      symbols=generator.instance_variable_get(:@symbol_ids)
      body=generator.instance_variable_get(:@snapshot).fetch('classes').filter_map do |name,klass|
        display=klass['display_name'] || ((klass['anonymous'] || klass['removed_constant']) ? nil : name)
        symbol=display && symbols[display]
        if_node(eq_local('class',klass.fetch('id')),push_return_i32(symbol)) if symbol
      end
      {'object_saved_class_names'=>body}
    end

    def class_value_sequences(generator)
      restored=generator.instance_variable_get(:@restored)
      body=generator.instance_variable_get(:@snapshot).fetch('objects').filter_map do |object|
        next unless object['kind']=='ClassRef'
        if_node(eq_local('class',generator.cid(object.fetch('name'))),push_return_i64(restored.offsets.fetch(object.fetch('id'))))
      end
      {'object_saved_class_values'=>body}
    end

    def attachment_sequences(generator)
      snapshot=generator.instance_variable_get(:@snapshot);restored=generator.instance_variable_get(:@restored)
      body=snapshot.fetch('classes').filter_map do |_name,klass|
        attached=klass['singleton_of'];next unless attached
        expression=attached.is_a?(String) ? call('vm_class_value',lit(:i32,generator.cid(attached))) : lit(:i64,restored.value_number(attached))
        [if_node(eq_local('class',klass.fetch('id')),[return_node(expression)])]
      end.flatten(1)
      {'object_saved_attachments'=>body}
    end

    def singleton_sequences(generator)
      snapshot=generator.instance_variable_get(:@snapshot);restored=generator.instance_variable_get(:@restored)
      class_rows=snapshot.fetch('classes').filter_map do |_name,klass|
        target=klass['singleton_class'];next unless target && generator.cid(target)>0
        kind=bin(:i32_eq,call('vm_kind',get('value')),lit(:i32,11))
        pointer=node(:i32_wrap_i64,children:[get('value')])
        stored=node(:i32_load,arguments:[32,4],children:[pointer])
        same=bin(:i32_eq,stored,lit(:i32,klass.fetch('id')))
        if_node(kind,[if_node(same,push_return_i32(generator.cid(target)))])
      end
      object_rows=snapshot.fetch('objects').filter_map do |object|
        target=object['singleton_class'];next unless target && generator.cid(target)>0
        address=restored.offsets.fetch(object.fetch('id'))
        if_node(bin(:i64_eq,get('value'),lit(:i64,address)),push_return_i32(generator.cid(target)))
      end
      {'object_saved_singletons'=>class_rows+object_rows}
    end

    def lexical_class_owner_sequences(generator)
      rows=generator.instance_variable_get(:@snapshot).fetch('classes')
      body=rows.filter_map do |name,klass|
        next unless name.include?('::') && !name.start_with?('SingletonClass:')
        parent=name.rpartition('::').first
        next unless generator.cid(parent)>0
        if_node(eq_local('class',klass.fetch('id')),push_return_i32(generator.cid(parent)))
      end
      {'object_saved_lexical_class_owner'=>body}
    end

    def subclasses_sequences(generator)
      body=generator.instance_variable_get(:@snapshot).fetch('classes').filter_map do |_name,klass|
        next if klass['module'] || klass['singleton_of'] || !klass['super']
        item=call('vm_class_value',lit(:i32,klass.fetch('id')))
        pushed=node('drop',children:[call('app_array_push',get('result'),item)])
        if_node(eq_local('class',klass.fetch('super')), [pushed])
      end
      {'object_saved_subclasses'=>body}
    end

    def constant_name_sequences(generator)
      symbols=generator.instance_variable_get(:@symbol_ids)
      body=generator.instance_variable_get(:@snapshot).fetch('classes').flat_map do |_owner,klass|
        klass.fetch('constants',{}).keys.filter_map do |name|
          next unless symbols[name]
          encoded=(symbols.fetch(name)<<3)|3
          pushed=node('drop',children:[call('app_array_push',get('result'),lit(:i64,encoded))])
          if_node(eq_local('owner',klass.fetch('id')),[pushed])
        end
      end
      {'object_saved_constant_names'=>body}
    end

    def class_variable_sequences(generator)
      snapshot=generator.instance_variable_get(:@snapshot);symbols=generator.instance_variable_get(:@symbol_ids);restored=generator.instance_variable_get(:@restored)
      body=snapshot.fetch('classes').flat_map do |_owner,klass|
        klass.fetch('class_variables',{}).filter_map do |name,value|
          next unless symbols[name]
          begin
            bits=restored.value_number(value)
          rescue StandardError
            next
          end
          same_name=bin(:i32_eq,get('name'),lit(:i32,symbols.fetch(name)))
          matching=bin(:i32_and,eq_local('owner',klass.fetch('id')),same_name)
          not_shadowed=node('i32_eqz',children:[node('global_get',arguments:['vm_class_variable_shadow'])])
          set_found=node('global_set',arguments:['vm_class_variable_found'],children:[lit(:i32,1)])
          if_node(matching,[if_node(not_shadowed,[set_found,return_node(lit(:i64,bits))])])
        end
      end
      {'object_saved_class_variables'=>body}
    end

    def class_variable_name_sequences(generator)
      snapshot=generator.instance_variable_get(:@snapshot);symbols=generator.instance_variable_get(:@symbol_ids)
      body=snapshot.fetch('classes').flat_map do |_owner,klass|
        klass.fetch('class_variables',{}).filter_map do |name,_value|
          next unless symbols[name]
          encoded=(symbols.fetch(name)<<3)|3
          local_value=call('vm_object_class_variable_local',get('candidate'),lit(:i32,symbols.fetch(name)))
          present=node('global_get',arguments:['vm_class_variable_found'])
          has_value=call('vm_object_array_has',get('result'),lit(:i64,encoded))
          absent=node('i32_eqz',children:[has_value])
          push=node('drop',children:[call('app_array_push',get('result'),lit(:i64,encoded))])
          condition=bin(:i32_and,present,absent)
          if_node(eq_local('candidate',klass.fetch('id')),[node('drop',children:[local_value]),if_node(condition,[push])])
        end
      end
      {'object_saved_class_variable_names'=>body}
    end

    def saved_constant_sequences(generator)
      snapshot=generator.instance_variable_get(:@snapshot);symbols=generator.instance_variable_get(:@symbol_ids);restored=generator.instance_variable_get(:@restored)
      nested=snapshot.fetch('classes').filter_map do |name,klass|
        next unless name.include?('::') && !name.start_with?('SingletonClass:')
        owner,_,short=name.rpartition('::');parent=snapshot['classes'][owner]
        next unless parent && symbols[short] && !parent.fetch('constants',{}).key?(short)
        name_match=bin(:i32_eq,get('name'),lit(:i32,symbols.fetch(short)))
        cond=bin(:i32_and,eq_local('owner',parent.fetch('id')),name_match)
        set_found=node('global_set',arguments:['vm_constant_found'],children:[lit(:i32,1)])
        if_node(cond,[set_found,return_node(call('vm_class_value',lit(:i32,klass.fetch('id'))))])
      end
      saved=snapshot.fetch('classes').flat_map do |_name,klass|
        klass.fetch('constants',{}).filter_map do |name,value|
          next unless symbols[name]
          begin
            bits=restored.value_number(value)
          rescue StandardError
            next
          end
          name_match=bin(:i32_eq,get('name'),lit(:i32,symbols.fetch(name)))
          cond=bin(:i32_and,eq_local('owner',klass.fetch('id')),name_match)
          set_found=node('global_set',arguments:['vm_constant_found'],children:[lit(:i32,1)])
          if_node(cond,[set_found,return_node(lit(:i64,bits))])
        end
      end
      {'object_saved_constants'=>nested+saved}
    end

    def ivar_index_sequences(generator)
      symbols=generator.instance_variable_get(:@symbol_ids);names=generator.instance_variable_get(:@ivars)
      {'object_ivar_indices'=>names.each_with_index.map { |name,index| if_node(bin(:i32_eq,get('name'),lit(:i32,symbols.fetch(name))),push_return_i32(index)) }}
    end

    def ivar_name_sequences(generator)
      symbols=generator.instance_variable_get(:@symbol_ids);names=generator.instance_variable_get(:@ivars)
      {'object_ivar_names'=>names.each_with_index.map { |name,index| if_node(eq_local('slot',index),push_return_i32(symbols.fetch(name))) }}
    end

    def native_arity_sequences(generator)
      arities={'object_id'=>0,'__id__'=>0,'class'=>0,'+'=>1,'-'=>1,'*'=>1,'/'=>1,'%'=>1,'=='=>1,'<=>'=>1,'size'=>0,'length'=>0,'empty?'=>0,'[]'=>1,'first'=>-1,'last'=>-1}
      symbols=generator.instance_variable_get(:@symbol_ids)
      {'object_method_native_arity'=>arities.filter_map { |name,arity| symbol=symbols[name]; if_node(eq_local('target',symbol),push_return_i64((arity<<3)|1)) if symbol }}
    end

    def native_method_owner_sequences(generator)
      names=%w[object_id __id__ class singleton_class equal? != ! nil? is_a? kind_of? instance_of? respond_to? send __send__ public_send to_s inspect freeze frozen? dup clone instance_variable_get instance_variable_set instance_variable_defined? instance_variables method]
      symbols=generator.instance_variable_get(:@symbol_ids);owner=generator.kernel_class
      body=names.filter_map do |name|
        symbol=symbols[name];next unless symbol
        if_node(eq_local('name',symbol),[node('local_set',arguments:['owner'],children:[lit(:i32,owner)])])
      end
      {'object_native_method_owner'=>body}
    end

    def native_barrier_sequences(generator)
      owners={
        'Object'=>%w[inspect to_s == equal? eql? hash class freeze frozen? nil? is_a? kind_of? instance_of? respond_to? send __send__ public_send instance_variable_get instance_variable_set instance_variables instance_variable_defined? object_id __id__],
        'Range'=>%w[initialize_copy], 'Class'=>%w[new superclass allocate name],
        'Method'=>%w[call [] == eql? owner receiver name arity parameters unbind super_method to_proc],
        'UnboundMethod'=>%w[== eql? owner name arity parameters bind bind_call super_method],
        'Integer'=>%w[+ - * / % modulo < <= > >= <=> == != eql? === hash abs magnitude -@ +@ to_i to_int to_f floor ceil truncate round & | ^ ~ << >> to_s inspect **],
        'Float'=>%w[+ - * / % modulo < <= > >= <=> == != eql? === hash abs magnitude -@ +@ to_i to_int to_f floor ceil truncate round finite? infinite? nan? to_s inspect **],
        'String'=>%w[== eql? hash <=> to_s to_str encode!], 'Symbol'=>%w[== eql? hash <=> to_s inspect to_sym],
        'Array'=>%w[== eql? hash length size empty? first last to_s],
        'Hash'=>%w[== eql? hash has_key? key? include? member? length size empty? keys values each each_pair each_key each_value [] []= default to_s],
        'NilClass'=>%w[== eql? hash to_s], 'TrueClass'=>%w[== eql? hash to_s], 'FalseClass'=>%w[== eql? hash to_s]
      }
      snapshot=generator.instance_variable_get(:@snapshot);symbols=generator.instance_variable_get(:@symbol_ids)
      body=owners.flat_map do |owner,names|
        next [] unless snapshot.fetch('classes').key?(owner)
        names.filter_map do |name|
          symbol=symbols[name];next unless symbol
          owner_id=generator.cid(owner)
          set_owner=node('global_set',arguments:['vm_found_owner'],children:[get('class')])
          set_name=node('global_set',arguments:['vm_found_name'],children:[get('name')])
          set_body=node('global_set',arguments:['vm_found_body'],children:[lit(:i64,0)])
          pieces=[]
          pieces << node('global_set',arguments:['vm_found_visibility'],children:[lit(:i32,1)]) if owner=='Range' && name=='initialize_copy'
          pieces.concat([set_owner,set_name,set_body,*push_return_i32(-3)])
          condition=bin(:i32_and,eq_local('class',owner_id),eq_local('name',symbol))
          if_node(condition,pieces)
        end
      end
      {'object_native_barriers'=>body}
    end

    def native_respond_to_sequences(generator)
      symbols=generator.instance_variable_get(:@symbol_ids)
      common=%w[instance_eval instance_exec tap then yield_self class singleton_class equal? == != ! nil? is_a? kind_of? instance_of? respond_to? send __send__ public_send to_s inspect freeze frozen? object_id __id__ dup clone instance_variable_get instance_variable_set instance_variable_defined? instance_variables]
      method_names=%w[to_proc owner name arity parameters source_location unbind bind bind_call eql? == receiver]
      returns_one=lambda do |names|
        names.filter_map { |name| symbol=symbols[name]; if_node(eq_local('name',symbol),push_return_i32(1)) if symbol }
      end
      body=[]
      method_test=bin(:i32_eq,call('vm_kind',get('self')),lit(:i32,20))
      method_calls=%w[call []].filter_map do |name|
        symbol=symbols[name];next unless symbol
        if_node(eq_local('name',symbol),[return_node(node('i32_eqz',children:[load(:i32_load,node('i32_wrap_i64',children:[get('self')]),36)]))])
      end
      body << if_node(method_test,returns_one.call(method_names)+method_calls)
      {2=>%w[size length empty? [] []= push << pop shift unshift first last to_a to_ary],
       3=>%w[size length empty? [] []= keys values to_h to_hash default default_proc],
       1=>%w[size length bytesize empty? [] to_s to_str],
       13=>%w[begin end exclude_end?],14=>%w[call [] arity lambda?]}.each do |kind,names|
        body << if_node(bin(:i32_eq,call('vm_kind',get('self')),lit(:i32,kind)),returns_one.call(names))
      end
      body.concat(returns_one.call(common))
      {'object_native_respond_to'=>body}
    end

    def mixin_sequences(generator, append: false)
      snapshot=generator.instance_variable_get(:@snapshot)
      body=snapshot.fetch('classes').flat_map do |_name,klass|
        %w[prepends includes].flat_map do |kind|
          Array(klass[kind]).filter_map do |mixin|
            mixin_id=generator.cid(mixin); next unless mixin_id>0
            condition=bin(:i32_and,eq_local('class',klass.fetch('id')),
              bin(:i32_eq,get('prepend'),lit(:i32,kind=='prepends' ? 1 : 0)))
            depth=bin(:i32_add,get('depth'),lit(:i32,1))
            if append
              [call('vm_object_append_ancestors',lit(:i32,mixin_id),get('result'),depth,get('start'))]
            else
              [set_local('id',call('vm_object_lookup',lit(:i32,mixin_id),get('name'),depth)),
               if_node(bin(:i32_ne,get('id'),lit(:i32,-1)),[return_node(get('id'))])]
            end.then { |ops| if_node(condition,ops) }
          end
        end
      end
      {append ? 'object_saved_ancestor_mixins' : 'object_saved_mixins'=>body}
    end

    def class_ivar_sequences(generator)
      snapshot=generator.instance_variable_get(:@snapshot);restored=generator.instance_variable_get(:@restored);symbols=generator.instance_variable_get(:@symbol_ids)
      body=snapshot.fetch('objects').select { |o| o['kind']=='Array' }.flat_map do |object|
        object.fetch('ivars',{}).filter_map do |name,value|
          next unless symbols[name]
          bits=restored.value_number(value) rescue next
          cond=bin(:i32_and,bin(:i64_eq,get('self'),lit(:i64,restored.offsets.fetch(object.fetch('id')))),
            bin(:i32_eq,get('name'),lit(:i32,symbols.fetch(name))))
          if_node(cond,[set_local('found',lit(:i32,1)),set_local('old',lit(:i64,bits))])
        end
      end
      body.concat(snapshot.fetch('classes').flat_map do |_name,klass|
        klass.fetch('ivars',{}).filter_map do |name,value|
          next unless symbols[name]
          bits=restored.value_number(value) rescue next
          is_class=bin(:i32_eq,call('vm_kind',get('self')),lit(:i32,11))
          class_id=bin(:i32_eq,load(:i32_load,node('i32_wrap_i64',children:[get('self')]),32),lit(:i32,klass.fetch('id')))
          same_name=bin(:i32_eq,get('name'),lit(:i32,symbols.fetch(name)))
          if_node(is_class,[if_node(bin(:i32_and,class_id,same_name),[set_local('found',lit(:i32,1)),set_local('old',lit(:i64,bits))])])
        end
      end)
      {'object_saved_class_ivars'=>body}
    end

    def ivar_list_sequences(generator)
      symbols=generator.instance_variable_get(:@symbol_ids)
      body=generator.instance_variable_get(:@ivars).filter_map do |name|
        next unless symbols[name]
        lookup=call('vm_object_ivar',get('self'),lit(:i32,symbols.fetch(name)),lit(:i64,0),lit(:i32,2))
        [set_local('t',lookup),set_local('value',node('local_set',arguments:['s'],children:[node('drop',children:[lit(:i32,0)])]))]
      end
      # Preserve vm_object_ivar's four-result stack protocol: status, value,
      # and slot are stored in the existing locals by the source emitter.
      body=generator.instance_variable_get(:@ivars).filter_map do |name|
        next unless symbols[name]
        [call('vm_object_ivar',get('self'),lit(:i32,symbols.fetch(name)),lit(:i64,0),lit(:i32,2)),
         set_local('t',node('local_set',arguments:['value'],children:[node('local_set',arguments:['s'])]))]
      end
      {'object_ivar_list'=>body}
    end

    def method_parameter_sequences(generator)
      return {'object_method_parameters'=>[]} unless generator.instance_variable_get(:@required_builtins).include?('parameters')
      symbols=generator.instance_variable_get(:@symbol_ids);ireps=generator.instance_variable_get(:@ireps)
      body=[]
      rest=symbols.fetch('rest')
      pair=[set_local('pair',call('new_array',lit(:i32,1))),
        node('i64_store',arguments:[0,8],children:[call('vm_array_data',get('pair')),lit(:i64,(rest<<3)|3)]),
        node('drop',children:[call('app_array_push',get('result'),get('pair'))]),return_node(get('result'))]
      body << if_node(eq_local('id',-7),pair)
      return {'object_method_parameters'=>body} if ENV['CHIBURU_REFLECTION_PARAMETER_TABLES']=='1'
      ireps.each do |record|
        enter=record.fetch('instructions',[]).first
        next unless enter && enter['op']=='ENTER'
        spec=enter.fetch('args').first;names=record.fetch('local_names',[]);slots=[]
        cursor=0
        (((spec>>18)&31)).times { slots << ['req',names[cursor]];cursor+=1 }
        (((spec>>13)&31)).times { slots << ['opt',names[cursor]];cursor+=1 }
        if (spec&4096)>0; slots << ['rest',names[cursor]];cursor+=1; end
        (((spec>>7)&31)).times { slots << ['req',names[cursor]];cursor+=1 }
        record.fetch('instructions',[]).select { |i| i['op']=='KARG' }.each { |i| slots << ['keyreq',record.fetch('symbols')[i.fetch('args')[1]]] }
        slots << ['keyrest',names[cursor]] if (spec&2)>0
        slots << ['block',names.last] if (spec&1)>0
        ops=slots.flat_map do |kind,name|
          fields=[set_local('pair',call('new_array',lit(:i32,name && symbols[name] ? 2 : 1))),
            node('i64_store',arguments:[0,8],children:[call('vm_array_data',get('pair')),lit(:i64,(symbols.fetch(kind)<<3)|3)])]
          fields << node('i64_store',arguments:[8,8],children:[call('vm_array_data',get('pair')),lit(:i64,(symbols.fetch(name)<<3)|3)]) if name && symbols[name]
          fields << node('drop',children:[call('app_array_push',get('result'),get('pair'))])
          fields
        end
        body << if_node(eq_local('id',record.fetch('id')),[*ops,return_node(get('result'))])
      end
      {'object_method_parameters'=>body}
    end

    def ivar_table_sequences(generator)
      symbols=generator.instance_variable_get(:@symbol_ids);names=generator.instance_variable_get(:@ivars)
      body=names.filter_map do |name|
        next unless symbols[name]
        lookup=call('vm_object_ivar',get('self'),lit(:i32,symbols.fetch(name)),lit(:i64,0),lit(:i32,2))
        # Multi-value call is followed by three local.set instructions in WAT.
        [lookup,node('local_set',arguments:['t']),node('local_set',arguments:['value']),node('local_set',arguments:['s']),
         if_node(bin(:i64_eq,get('value'),lit(:i64,6)),[node('drop',children:[call('app_array_push',get('result'),lit(:i64,(symbols.fetch(name)<<3)|3))])])]
      end.flatten(1)
      {'object_ivar_list'=>body}
    end

    def saved_constants_sequence(generator)
      snapshot=generator.instance_variable_get(:@snapshot);symbols=generator.instance_variable_get(:@symbol_ids);restored=generator.instance_variable_get(:@restored)
      require_relative 'object_shell_native_ir'
      body=ObjectShellNativeIR.generic_constant_sequence(generator)
      body.each do |branch|
        then_body=branch.fetch('bodies').first
        if then_body.first && then_body.first['op']=='return'
          then_body.unshift(node('global_set',arguments:['vm_constant_found'],children:[lit(:i32,1)]))
        end
      end
      {'constants'=>body}
    end

    def method_metadata_sequence(generator)
      if ENV.fetch('CHIBURU_METHOD_LOOKUP_TABLES','0')=='1'
        return {'object_saved_method_metadata_search'=>[
          set_local('id',call('vm_object_saved_method_lookup',get('class'),get('name'))),
          if_node(bin(:i32_ne,get('id'),lit(:i32,-1)),[return_node(get('id'))])
        ]}
      end
      snapshot=generator.instance_variable_get(:@snapshot);symbols=generator.instance_variable_get(:@symbol_ids);restored=generator.instance_variable_get(:@restored)
      body=[]
      snapshot.fetch('classes').each do |_owner,klass|
        Array(klass['undefined_methods']).each do |name|
          next unless symbols[name]
          cond=bin(:i32_and,eq_local('class',klass.fetch('id')),bin(:i32_eq,get('name'),lit(:i32,symbols.fetch(name))))
          body << if_node(cond,push_return_i32(-2))
        end
      end
      snapshot.fetch('method_native_aliases',{}).each do |key,value|
        owner,name=key.split('#',2);next unless symbols[name] && symbols[value['name']]
        cond=bin(:i32_and,eq_local('class',generator.cid(owner)),bin(:i32_eq,get('name'),lit(:i32,symbols.fetch(name))))
        body << if_node(cond,[node('global_set',arguments:['vm_found_name'],children:[lit(:i32,symbols.fetch(value['name']))]),*push_return_i32(-3)])
      end
      snapshot.fetch('method_closures',{}).each do |key,value|
        owner,name=key.split('#',2);next unless symbols[name]
        bits=restored.value_number(value) rescue next
        cond=bin(:i32_and,eq_local('class',generator.cid(owner)),bin(:i32_eq,get('name'),lit(:i32,symbols.fetch(name))))
        body << if_node(cond,[node('global_set',arguments:['vm_found_body'],children:[lit(:i64,bits)])])
      end
      definitions=snapshot.fetch('method_definition_names',{}).merge(snapshot.fetch('saved_method_original_names',{}))
      definitions.each do |key,original|
        owner,name=key.split('#',2);next unless symbols[name] && symbols[original]
        cond=bin(:i32_and,eq_local('class',generator.cid(owner)),bin(:i32_eq,get('name'),lit(:i32,symbols.fetch(name))))
        body << if_node(cond,[node('global_set',arguments:['vm_found_name'],children:[lit(:i32,symbols.fetch(original))])])
      end
      methods=generator.instance_variable_get(:@active_methods).filter_map do |key,id|
        owner,name=key.split('#',2);next unless name && symbols[name] && generator.cid(owner)>0
        cond=bin(:i32_and,eq_local('class',generator.cid(owner)),bin(:i32_eq,get('name'),lit(:i32,symbols.fetch(name))))
        if_node(cond,push_return_i32(id))
      end
      body.concat(methods)
      {'object_saved_method_metadata_search'=>body}
    end

    def copy_saved_methods_sequence(generator)
      methods=generator.instance_variable_get(:@active_methods);snapshot=generator.instance_variable_get(:@snapshot)
      symbols=generator.instance_variable_get(:@symbol_ids);restored=generator.instance_variable_get(:@restored)
      rows=methods.filter_map do |key,id|
        owner,name=key.split('#',2);next unless name && generator.cid(owner)>0 && symbols[name]
        body=begin
          value=snapshot.fetch('method_closures',{})[key]
          value ? restored.value_number(value) : 0
        rescue StandardError
          0
        end
        visibility=snapshot.fetch('method_visibility',{}).fetch(key,'public')
        code=visibility=='private' ? 1 : visibility=='protected' ? 2 : 0
        [generator.cid(owner),symbols.fetch(name),id,body & 0xffff_ffff_ffff_ffff,code].pack('V3Q<V')
      end
      return {'object_copy_saved_methods'=>[]} if rows.empty?
      table=generator.blob(rows.join)
      ptr=bin(:i32_add,lit(:i32,table),bin(:i32_mul,get('i'),lit(:i32,24)))
      source_owner=load(:i32_load,get('p'))
      target=call('alloc',lit(:i32,32))
      ops=[set_local('p',ptr),
        if_node(bin(:i32_eq,get('source'),source_owner),[
          set_local('q',target),
          node('i32_store',arguments:[0,4],children:[get('q'),node('global_get',arguments:['vm_object_methods'])]),
          node('i32_store',arguments:[4,4],children:[get('q'),get('target')]),
          node('i32_store',arguments:[8,4],children:[get('q'),load(:i32_load,get('p'),4)]),
          node('i32_store',arguments:[12,4],children:[get('q'),load(:i32_load,get('p'),8)]),
          node('i64_store',arguments:[16,8],children:[get('q'),load(:i64_load,get('p'),12,8)]),
          node('i32_store',arguments:[24,4],children:[get('q'),get('target')]),
          node('i32_store',arguments:[28,4],children:[get('q'),load(:i32_load,get('p'),4)]),
          node('global_set',arguments:['vm_object_methods'],children:[get('q')]),
          call('vm_object_store_visibility',get('target'),load(:i32_load,get('p'),4),load(:i32_load,get('p'),20))
        ])]
      loop=node('block',arguments:['saved_done'],bodies:[[
        node('loop',arguments:['saved'],bodies:[[
          node('br_if',arguments:['saved_done'],children:[bin(:i32_ge_u,get('i'),lit(:i32,rows.length))]),
          *ops,set_local('i',bin(:i32_add,get('i'),lit(:i32,1))),node('br',arguments:['saved'])
        ]])
      ]])
      {'object_copy_saved_methods'=>[set_local('i',lit(:i32,0)),loop]}
    end

    def global_name_sequences(generator)
      symbols=generator.instance_variable_get(:@symbol_ids)
      pointer=generator.object_global_presence
      body=symbols.filter_map do |name,id|
        next unless name.start_with?('$')
        present=load(:i32_load8_u,lit(:i32,pointer+id),0,1)
        encoded=(id<<3)|3
        pushed=node('drop',children:[call('app_array_push',get('result'),lit(:i64,encoded))])
        if_node(present,[pushed])
      end
      {'object_global_names'=>body}
    end

    def local_name_sequences(generator)
      snapshot=generator.instance_variable_get(:@snapshot);symbols=generator.instance_variable_get(:@symbol_ids)
      if ENV.fetch('CHIBURU_REFLECTION_NAME_TABLES','0')=='1'
        rows=snapshot.fetch('ireps').to_h do |record|
          [record.fetch('id'),record.fetch('local_names',[]).compact.map { |name| symbols.fetch(name) }]
        end
        table,count=generator.object_reflection_list_table(rows)
        directory=get('p')
        current=node('global_get',arguments:['vm_object_current_irep'])
        pointer=bin(:i32_add,lit(:i32,table),bin(:i32_mul,current,lit(:i32,8)))
        body=[if_node(bin(:i32_lt_u,current,lit(:i32,count)),[
          set_local('p',pointer),
          set_local('n',load(:i32_load, get('p'),4)),
          set_local('p',load(:i32_load,get('p'))),
          node('block',arguments:['names_done'],bodies:[[
            node('loop',arguments:['names'],bodies:[[
              node('br_if',arguments:['names_done'],children:[bin(:i32_ge_u,get('i'),get('n'))]),
              node('drop',children:[call('app_array_push',get('result'),
                bin(:i64_or,
                  bin(:i64_shl,node('i64_extend_i32_u',children:[load(:i32_load,bin(:i32_add,get('p'),bin(:i32_mul,get('i'),lit(:i32,4))))]),lit(:i64,3)),lit(:i64,3))) ]),
              set_local('i',bin(:i32_add,get('i'),lit(:i32,1))),
              node('br',arguments:['names'])
            ]])
          ]])
        ])]
        return {'object_local_names'=>body}
      end
      body=snapshot.fetch('ireps').filter_map do |record|
        names=record.fetch('local_names',[]).compact
        next if names.empty?
        pushes=names.filter_map do |name|
          symbol=symbols[name];next unless symbol
          node('drop',children:[call('app_array_push',get('result'),lit(:i64,(symbol<<3)|3))])
        end
        if_node(bin(:i32_eq,node('global_get',arguments:['vm_object_current_irep']),lit(:i32,record.fetch('id'))),pushes)
      end
      {'object_local_names'=>body}
    end

    def lexical_owner_sequences(generator)
      snapshot=generator.instance_variable_get(:@snapshot)
      owners=snapshot.fetch('irep_owners',{}).dup
      snapshot.fetch('objects').select { |object| object['kind']=='Closure' }.each do |object|
        saved=snapshot.fetch('objects').find { |value| value['id']==object.dig('self','ref') }
        owners[object.fetch('irep').to_s] ||= saved['name'] if saved && saved['kind']=='ClassRef'
      end
      if ENV.fetch('CHIBURU_REFLECTION_NAME_TABLES','0')=='1'
        count=([snapshot.fetch('ireps').map { |record| record['id'] }.max || -1,*owners.keys.map { |id| Integer(id) }.select { |id| id>=0 }].max || -1)+1
        values=Array.new(count,0)
        owners.each do |id,name|
          index=Integer(id);owner=generator.cid(name)
          values[index]=owner if index>=0 && index<count && owner>0
        end
        table=generator.blob(values.pack('V*'))
        address=bin(:i32_add,lit(:i32,table),bin(:i32_mul,get('id'),lit(:i32,4)))
        loaded=load(:i32_load,address)
        {'object_saved_lexical_owners'=>[if_node(bin(:i32_lt_u,get('id'),lit(:i32,count)),[
          if_node(loaded,[return_node(loaded)])
        ])]}
      else
        body=owners.filter_map do |id,name|
          owner=generator.cid(name);next unless owner>0
          if_node(eq_local('id',Integer(id)),push_return_i32(owner))
        end
        {'object_saved_lexical_owners'=>body}
      end
    end

    def nesting_sequences(generator)
      snapshot=generator.instance_variable_get(:@snapshot)
      rows=snapshot.fetch('irep_nesting',{})
      if ENV.fetch('CHIBURU_REFLECTION_NAME_TABLES','0')=='1'
        values=rows.to_h { |id,names| [Integer(id),names.map { |name| generator.cid(name) }] }
        table,count=generator.object_reflection_list_table(values)
        table_pointer=bin(:i32_add,lit(:i32,table),bin(:i32_mul,get('id'),lit(:i32,8)))
        body=[if_node(bin(:i32_lt_u,get('id'),lit(:i32,count)),[
          set_local('p',table_pointer),set_local('n',load(:i32_load,get('p'),4)),set_local('p',load(:i32_load,get('p'))),
          if_node(get('p'),[
            set_local('result',call('new_array',get('n'))),
            node('block',arguments:['nesting_done'],bodies:[[
              node('loop',arguments:['nesting'],bodies:[[
                node('br_if',arguments:['nesting_done'],children:[bin(:i32_ge_u,get('i'),get('n'))]),
                node('i64_store',arguments:[0,8],children:[
                  bin(:i32_add,call('vm_array_data',get('result')),bin(:i32_mul,get('i'),lit(:i32,8))),
                  call('vm_class_value',load(:i32_load,bin(:i32_add,get('p'),bin(:i32_mul,get('i'),lit(:i32,4)))))
                ]),
                set_local('i',bin(:i32_add,get('i'),lit(:i32,1))),node('br',arguments:['nesting'])
              ]])
            ]]),
            return_node(get('result'))
          ])
        ])]
        {'object_saved_nesting'=>body}
      else
        body=rows.map do |id,names|
          stores=names.each_with_index.map do |name,index|
            node('i64_store',arguments:[index*8,8],children:[call('vm_array_data',get('result')),call('vm_class_value',lit(:i32,generator.cid(name)))])
          end
          if_node(eq_local('id',Integer(id)),[set_local('result',call('new_array',lit(:i32,names.length))),*stores,return_node(get('result'))])
        end
        {'object_saved_nesting'=>body}
      end
    end

    def visibility_sequences(generator)
      if ENV.fetch('CHIBURU_METHOD_LOOKUP_TABLES','0')=='1'
        layout=generator.object_method_lookup_layout
        rows=layout.fetch(:rows);directory=layout.fetch(:directory);count=layout.fetch(:class_count)
        dir=get('dir');start=get('start');lo=get('lo');hi=get('hi');mid=get('mid');p=get('p');owner=get('owner');name=get('name')
        address=lambda { |base,index,stride| bin(:i32_add,lit(:i32,base),bin(:i32_mul,index,lit(:i32,stride))) }
        load_at=lambda { |base,offset| load(:i32_load,bin(:i32_add,base,lit(:i32,offset))) }
        set_mid=set_local('mid',bin(:i32_shr_u,bin(:i32_add,lo,hi),lit(:i32,1)))
        set_p=set_local('p',address.call(rows,mid,24))
        compare=bin(:i32_lt_u,load(:i32_load,p),name)
        update_lo=set_local('lo',bin(:i32_add,mid,lit(:i32,1)))
        search=node('block',arguments:['visibility_search_done'],bodies:[[
          node('loop',arguments:['visibility_search'],bodies:[[
            node('br_if',arguments:['visibility_search_done'],children:[bin(:i32_ge_u,lo,hi)]),
            set_mid,set_p,
            node('if',children:[compare],bodies:[[update_lo],[set_local('hi',mid)]]),
            node('br',arguments:['visibility_search'])
          ]])
        ]])
        end_index=bin(:i32_add,start,load(:i32_load,dir,4))
        found=[set_local('p',address.call(rows,lo,24)),
          if_node(bin(:i32_eq,load(:i32_load,p),name),[
            return_node(node('i32_shr_u',children:[load(:i32_load,p,20),lit(:i32,8)]))
          ])]
        prefix=[if_node(bin(:i32_lt_u,owner,lit(:i32,count)),[
          set_local('dir',bin(:i32_add,lit(:i32,directory),bin(:i32_mul,owner,lit(:i32,8)))),
          set_local('start',load(:i32_load,dir)),set_local('hi',bin(:i32_add,start,load(:i32_load,dir,4))),
          set_local('lo',start),search,
          if_node(bin(:i32_lt_u,lo,end_index),found)
        ])]
        {'object_saved_visibility'=>prefix}
      else
        rows=generator.instance_variable_get(:@snapshot).fetch('method_visibility',{})
        symbols=generator.instance_variable_get(:@symbol_ids)
        body=rows.filter_map do |key,visibility|
          owner,name=key.split('#',2);symbol=symbols[name];next unless symbol
          value=visibility=='private' ? 1 : visibility=='protected' ? 2 : 0
          condition=bin(:i32_and,eq_local('owner',generator.cid(owner)),eq_local('name',symbol))
          if_node(condition,push_return_i32(value))
        end
        {'object_saved_visibility'=>body}
      end
    end

    def visibility_locals
      ENV.fetch('CHIBURU_METHOD_LOOKUP_TABLES','0')=='1' ? [['dir','i32'],['start','i32'],['lo','i32'],['hi','i32'],['mid','i32']] : []
    end

    def saved_method_definitions(generator)
      return {'object_saved_method_runtime'=>[]} unless ENV.fetch('CHIBURU_METHOD_LOOKUP_TABLES','0')=='1'
      layout=generator.object_method_lookup_layout
      rows=layout.fetch(:rows);directory=layout.fetch(:directory);count=layout.fetch(:class_count)
      globals=[
        ['vm_object_saved_method_rows',rows],
        ['vm_object_saved_method_directory',directory],
        ['vm_object_saved_method_class_count',count]
      ].map { |id,value| {'kind'=>'global','id'=>id,'type'=>'i32','mutable'=>false,'value'=>value} }
      body=[]
      body << if_node(bin(:i32_ge_u,get('class'),node('global_get',arguments:['vm_object_saved_method_class_count'])),push_return_i32(-1))
      body << set_local('dir',bin(:i32_add,node('global_get',arguments:['vm_object_saved_method_directory']),bin(:i32_mul,get('class'),lit(:i32,8))))
      body << set_local('start',load(:i32_load,get('dir')))
      body << set_local('end',bin(:i32_add,get('start'),load(:i32_load,get('dir'),4)))
      body << set_local('lo',get('start')) << set_local('hi',get('end'))
      search=node('block',arguments:['method_search_done'],bodies:[[
        node('loop',arguments:['method_search'],bodies:[[
          node('br_if',arguments:['method_search_done'],children:[bin(:i32_ge_u,get('lo'),get('hi'))]),
          set_local('mid',bin(:i32_shr_u,bin(:i32_add,get('lo'),get('hi')),lit(:i32,1))),
          set_local('p',bin(:i32_add,node('global_get',arguments:['vm_object_saved_method_rows']),bin(:i32_mul,get('mid'),lit(:i32,24)))),
          node('if',children:[bin(:i32_lt_u,load(:i32_load,get('p')),get('name'))],
            bodies:[[set_local('lo',bin(:i32_add,get('mid'),lit(:i32,1)))],[set_local('hi',get('mid'))]]),
          node('br',arguments:['method_search'])
        ]])
      ]])
      body << search
      row_ptr=lambda { bin(:i32_add,node('global_get',arguments:['vm_object_saved_method_rows']),bin(:i32_mul,get('lo'),lit(:i32,24))) }
      body << if_node(bin(:i32_lt_u,get('lo'),get('end')),[
        set_local('p',row_ptr.call),
        if_node(bin(:i32_eq,load(:i32_load,get('p')),get('name')),[
          set_local('flags',bin(:i32_and,load(:i32_load,get('p'),20),lit(:i32,255))),
          if_node(bin(:i32_and,get('flags'),lit(:i32,1)),push_return_i32(-2)),
          if_node(bin(:i32_and,get('flags'),lit(:i32,2)),[
            node('global_set',arguments:['vm_found_name'],children:[load(:i32_load,get('p'),16)]),*push_return_i32(-3)
          ]),
          if_node(bin(:i32_and,get('flags'),lit(:i32,4)),[
            node('global_set',arguments:['vm_found_body'],children:[load(:i64_load,get('p'),8,8)])
          ]),
          if_node(load(:i32_load,get('p'),16),[node('global_set',arguments:['vm_found_name'],children:[load(:i32_load,get('p'),16)])]),
          return_node(load(:i32_load,get('p'),4))
        ])
      ])
      body << lit(:i32,-1)
      globals << {'kind'=>'function','id'=>'vm_object_saved_method_lookup',
        'params'=>[['class','i32'],['name','i32']],'results'=>['i32'],
        'locals'=>[['dir','i32'],['start','i32'],['end','i32'],['lo','i32'],['hi','i32'],['mid','i32'],['p','i32'],['flags','i32']],
        'exports'=>[],'body'=>body}
      {'object_saved_method_runtime'=>globals}
    end

    def arity_definitions(generator)
      texts=['wrong number of arguments (given ', ', expected ', ')', '..', '+']
      pointers=texts.map { |text| [generator.blob(text.b),text.bytesize] }
      scalar=lambda do |local|
        call('vm_scalar_text',call('vm_tag_int',node('i64_extend_i32_u',children:[get(local)])))
      end
      expected=call('vm_scalar_text',call('vm_tag_int',node('i64_extend_i32_u',children:[get('minimum')])))
      body=[set_local('expected',expected)]
      body << if_node(bin(:i32_lt_s,get('maximum'),lit(:i32,0)),[
        set_local('expected',call('string_concat',get('expected'),call('string_copy',lit(:i32,pointers[4][0]),lit(:i32,pointers[4][1]))))
      ])
      # Encode the exclusive and bounded maximum formats from the source
      # helper as typed expression trees.
      dotted=call('string_copy',lit(:i32,pointers[3][0]),lit(:i32,pointers[3][1]))
      with_dots=call('string_concat',get('expected'),dotted)
      bounded_text=call('string_concat',with_dots,scalar.call('maximum'))
      bounded=if_node(bin(:i32_ne,get('minimum'),get('maximum')),[set_local('expected',bounded_text)])
      body[1]['bodies'] << [bounded]
      message=call('string_concat',
        call('string_concat',
          call('string_concat',
            call('string_concat',call('string_copy',lit(:i32,pointers[0][0]),lit(:i32,pointers[0][1])),scalar.call('given')),
            call('string_copy',lit(:i32,pointers[1][0]),lit(:i32,pointers[1][1]))),
          get('expected')),
        call('string_copy',lit(:i32,pointers[2][0]),lit(:i32,pointers[2][1])))
      body << set_local('message',message)
      body << call('vm_exception_new',lit(:i32,generator.argument_error_class),get('message'),lit(:i32,1),lit(:i64,0),lit(:i64,0))
      {'object_arity_runtime'=>[{'kind'=>'function','id'=>'vm_object_arity_error',
        'params'=>[['given','i32'],['minimum','i32'],['maximum','i32']],
        'results'=>['i64'],'locals'=>[['message','i64'],['expected','i64']],
        'exports'=>[],'body'=>body}]}
    end


    # Implemented metadata sequences are returned by semantic key. Unbound
    # keys are rejected by NativeFoldedRecipeIR rather than replaced by text.
    def sequences(generator)
      BINDING_PLAN.each_with_object({}) do |entry,values|
        next unless entry['kind']=='sequence'
        values[entry.fetch('key')]=sequence_value(generator,entry.fetch('source'))
      end
    end

    def sequence_value(generator,key)
      builders={
        'object_saved_parent'=>:class_parent_sequences,
        'object_saved_class_flags'=>:class_flag_sequences,
        'object_saved_class_names'=>:class_name_sequences,
        'object_saved_class_values'=>:class_value_sequences,
        'object_saved_attachments'=>:attachment_sequences,
        'object_saved_singletons'=>:singleton_sequences,
        'object_saved_lexical_class_owner'=>:lexical_class_owner_sequences,
        'object_saved_subclasses'=>:subclasses_sequences,
        'object_saved_constant_names'=>:constant_name_sequences,
        'object_saved_class_variables'=>:class_variable_sequences,
        'object_saved_class_variable_names'=>:class_variable_name_sequences,
        'object_saved_constants'=>:saved_constant_sequences,
        'object_ivar_indices'=>:ivar_index_sequences,
        'object_ivar_names'=>:ivar_name_sequences,
        'object_method_native_arity'=>:native_arity_sequences,
        'object_native_method_owner'=>:native_method_owner_sequences,
        'object_native_barriers'=>:native_barrier_sequences,
        'object_native_respond_to'=>:native_respond_to_sequences,
        'object_global_names'=>:global_name_sequences,
        'object_local_names'=>:local_name_sequences,
        'object_saved_lexical_owners'=>:lexical_owner_sequences,
        'object_saved_nesting'=>:nesting_sequences,
        'object_saved_visibility'=>:visibility_sequences,
        'object_saved_mixins'=>:mixin_sequences,
        'object_saved_ancestor_mixins'=>:ancestor_mixin_sequences,
        'object_saved_class_ivars'=>:class_ivar_sequences,
        'object_method_parameters'=>:method_parameter_sequences,
        'object_ivar_list'=>:ivar_table_sequences,
        'constants'=>:saved_constants_sequence,
        'object_saved_method_metadata_search'=>:method_metadata_sequence,
        'object_copy_saved_methods'=>:copy_saved_methods_sequence
      }.fetch(key) { raise ModuleIR::Invalid,"unknown object sequence #{key}" }
      send(builders,generator).fetch(key)
    end

    def ancestor_mixin_sequences(generator) = mixin_sequences(generator,append:true)

    def constant_value(generator,name)
      # A regenerated recipe can retain converter-owned occurrence suffixes
      # in the source slot; resolve the semantic binding name before asking
      # the generator for its numeric layout value.
      name=name.to_s.sub(/__(?:\d+)(?:__\d+)*\z/,'')
      value=if defined?(ArrayOperations::WAT_CONSTANTS) && ArrayOperations::WAT_CONSTANTS.key?(name)
        ArrayOperations::WAT_CONSTANTS.fetch(name)
      else
        generator.public_send(name)
      end
      raise ModuleIR::Invalid,"OBJECT binding #{name} must be an Integer" unless value.instance_of?(Integer)
      value
    end

    def constants(generator)
      BINDING_PLAN.each_with_object({}) do |entry,values|
        next unless entry['kind']=='constant'
        values[entry.fetch('key')]=constant_value(generator,entry.fetch('source'))
      end
    end

    def definitions(generator)
      BINDING_PLAN.each_with_object({}) do |entry,values|
        next unless entry['kind']=='definition'
        source=entry.fetch('source')
        fields=case source
        when 'object_arity_runtime' then arity_definitions(generator).fetch(source)
        when 'object_saved_method_runtime' then saved_method_definitions(generator).fetch(source)
        else raise ModuleIR::Invalid,"unknown object definition #{source}"
        end
        values[entry.fetch('key')]=fields
      end
    end
    def locals(_generator)
      BINDING_PLAN.each_with_object({}) do |entry,values|
        next unless entry['kind']=='local'
        values[entry.fetch('key')]=visibility_locals
      end
    end

    # Lexical method identity must follow the executable closure frame around
    # vm_exec. These insertions are made on bound folded trees, before the
    # final writer, because the object recipe is emitted through a deferred
    # runtime callback.
    def lexical_super_transform!(fields)
      anchors={
        'vm_object_call_closure'=>->(n){ n['op']=='local_get' && n['arguments']==['s'] },
        'vm_object_eval'=>->(n){ n['op']=='if' && n.dig('children',0,'op')=='i32_eq' && n.dig('children',0,'children',0,'op')=='local_get' && n.dig('children',0,'children',0,'arguments')==['s'] },
        'vm_object_class_new'=>->(n){ n['op']=='call' && n['arguments']==['vm_object_store_visibility'] }
      }
      fields.each do |field|
        anchor=anchors[field['id']]
        next unless anchor
        unless field['locals'].any?{|local|local[0]=='lexical_super_old'}
          local_index=field['locals'].index{|local|local[0]=='old_scope'}
          raise ModuleIR::Invalid,'old_scope local missing' unless local_index
          field['locals'].insert(local_index,['lexical_super_old','i64'])
        end
        insert_before = lambda do |nodes, predicate, inserted|
          nodes.each_with_index do |item,index|
            if predicate.call(item)
              nodes.insert(index,*inserted)
              return true
            end
            return true if insert_before.call(item.fetch('children',[]), predicate, inserted)
            item.fetch('bodies',[]).each do |body|
              return true if insert_before.call(body, predicate, inserted)
            end
          end
          false
        end
        ptr=field['id']=='vm_object_call_closure' ? get('p') : node(:i32_wrap_i64,children:[get('block')])
        enter=set_local('lexical_super_old',call('vm_lexical_super_enter',ptr))
        enter_anchor=field['id']=='vm_object_call_closure' ?
          ->(n){n['op']=='local_set' && n['arguments']==['old_scope']} :
          ->(n){n['op']=='call' && n['arguments']==['vm_exec']}
        raise ModuleIR::Invalid,"missing lexical super enter anchor in #{field['id']}" unless insert_before.call(field.fetch('body'),enter_anchor,[enter])
        # The anchor predicate is searched after the enter insertion. A fresh
        # recursive walk is needed because nested bodies are independent arrays.
        after_exec=false
        restore_anchor=->(n){
          if n['op']=='call' && n['arguments']==['vm_exec']
            after_exec=true
            false
          else
            after_exec && anchor.call(n)
          end
        }
        raise ModuleIR::Invalid,"missing lexical super restore anchor in #{field['id']}" unless insert_before.call(field.fetch('body'),restore_anchor,[call('vm_lexical_super_restore',get('lexical_super_old'))])
      end
      fields
    end

    def runtime_fields(generator)
      scalar={};sequence={};definition={}
      BINDING_PLAN.each do |entry|
        source=entry.fetch('source');key=entry.fetch('key')
        case entry.fetch('kind')
        when 'constant' then scalar[key]=constant_value(generator,source)
        when 'sequence' then sequence[key]=sequence_value(generator,source)
        when 'local' then sequence[key]=visibility_locals
        when 'definition'
          definition[key]=case source
          when 'object_arity_runtime' then arity_definitions(generator).fetch(source)
          when 'object_saved_method_runtime' then saved_method_definitions(generator).fetch(source)
          else raise ModuleIR::Invalid,"unknown object definition #{source}"
          end
        end
      end
      fields=Marshal.load(Marshal.dump(RECIPE.bind(constants:scalar,sequences:sequence,definitions:definition).fields))
      lexical_super_transform!(fields)
      if generator.respond_to?(:backref_irs)
        wrapper=fields.find{|field|field['kind']=='function' && field['id']=='vm_exec'}
        raise ModuleIR::Invalid,'object execution wrapper is missing' unless wrapper
        wrapper['id']='vm_exec_body'
      end
      IR::Template.new({'schema'=>'chiburu.native-folded-ir','version'=>1,'fields'=>fields})
        .bind(constants:scalar,sequences:sequence,definitions:definition).write_fields
    end
  end
end
