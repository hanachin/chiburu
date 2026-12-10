# frozen_string_literal: true
require_relative 'native_folded_recipe_ir'
require_relative 'native_equality'

module ChiburuPrototype
  module ObjectShellNativeIR
    IR = ModuleIR::NativeFoldedRecipeIR
    TEMPLATE = IR::Template.load(File.expand_path('native_ir/folded/object_shell_saved.json', __dir__))
    IDS = {
      'class'=>%w[vm_class],
      'parent'=>%w[vm_parent_saved],
      'lookup'=>%w[vm_lookup_saved],
      'constant'=>%w[vm_constant_saved],
      'is_a'=>%w[vm_is_a_saved],
      'closure'=>%w[vm_closure],
      'class_value'=>%w[vm_class_value_saved]
    }.freeze

    module_function

    def write(generator, slot)
      ids=IDS.fetch(slot.to_s)
      selected=TEMPLATE.document.fetch('fields').select { |field| ids.include?(field['id']) || ids.include?("#{field['id']}_saved") }
      fields=selected.filter_map do |field|
        if ids.include?("#{field['id']}_saved")
          copy=Marshal.load(Marshal.dump(field));copy['id'] += '_saved';copy
        elsif ids.include?(field['id']) && !%w[class closure].include?(slot.to_s)
          Marshal.load(Marshal.dump(field))
        end
      end
      if slot.to_s=='lookup'
        field=fields.find { |candidate| candidate['id']=='vm_lookup_saved' }
        native_equality_barriers!(field,generator)
      end
      if slot.to_s=='class'
        canonical=Marshal.load(Marshal.dump(selected.find { |field| field['id']=='vm_class' }))
        immediate_class_arms!(canonical.fetch('body'),generator)
        replace_module_class!(canonical.fetch('body'),generator)
        fields << canonical
      elsif slot.to_s=='closure'
        canonical=Marshal.load(Marshal.dump(selected.find { |field| field['id']=='vm_closure' }))
        lexical_super_save!(canonical.fetch('body'))
        fields << canonical
      end
      constants={
        'integer_class'=>generator.cid('Integer'),'string_class'=>generator.cid('String'),
        'array_class'=>generator.cid('Array'),'hash_class'=>generator.cid('Hash'),
        'runtime_error_class'=>generator.cid('RuntimeError'),
        'class_count'=>generator.class_count,'class_table'=>generator.class_table,
        'method_count'=>generator.method_count,'method_table'=>generator.method_table,
        'proc_class'=>generator.cid('Proc')
      }
      constants.merge!('symbol_class'=>generator.cid('Symbol'),'nil_class'=>generator.cid('NilClass'),
        'true_class'=>generator.cid('TrueClass'),'false_class'=>generator.cid('FalseClass'))
      sequences={}
      sequences['constants']=generic_constant_sequence(generator) if slot.to_s=='constant'
      IR::Template.new({'schema'=>'chiburu.native-folded-ir','version'=>1,'fields'=>fields})
        .bind(constants:constants,sequences:sequences).write_fields
    end

    def generic_constant_sequence(generator)
      symbols=generator.instance_variable_get(:@symbol_ids)
      snapshot=generator.instance_variable_get(:@snapshot)
      scalar=snapshot.fetch('scalar_constants',{}).filter_map do |name,_value|
        id=symbols[name]
        next unless id
        {'op'=>'if','arguments'=>[],'children'=>[
          {'op'=>'i32_eq','arguments'=>[],'children'=>[
            {'op'=>'local_get','arguments'=>['name'],'children'=>[],'bodies'=>[],'results'=>[]},
            {'op'=>'i32_const','arguments'=>[id],'children'=>[],'bodies'=>[],'results'=>[]}
          ],'bodies'=>[],'results'=>[]}
        ],'bodies'=>[[{'op'=>'return','arguments'=>[],'children'=>[
          {'op'=>'i64_const','arguments'=>[generator.scalar_constant_bits(name)],'children'=>[],'bodies'=>[],'results'=>[]}
        ],'bodies'=>[]}]],'results'=>[]}
      end
      classes=snapshot.fetch('classes').filter_map do |name,data|
        id=symbols[name]
        next unless id
        {'op'=>'if','arguments'=>[],'children'=>[
          {'op'=>'i32_eq','arguments'=>[],'children'=>[
            {'op'=>'local_get','arguments'=>['name'],'children'=>[],'bodies'=>[],'results'=>[]},
            {'op'=>'i32_const','arguments'=>[id],'children'=>[],'bodies'=>[],'results'=>[]}
          ],'bodies'=>[],'results'=>[]}
        ],'bodies'=>[[{'op'=>'local_set','arguments'=>['class'],'children'=>[
          {'op'=>'i32_const','arguments'=>[data.fetch('id')],'children'=>[],'bodies'=>[],'results'=>[]}
        ],'bodies'=>[],'results'=>[]}]],'results'=>[]}
      end
      scalar+classes
    end

    def replace_module_class!(nodes,generator)
      found=false
      scan=lambda do |items|
       items.each do |node|
        if node['op']=='if' && object_kind_condition?(node.fetch('children',[]).first)
          ret=node.fetch('bodies',[]).first&.find { |item| item['op']=='return' }
          next unless ret
          ret['children']=[{
            'op'=>'select','arguments'=>[],'children'=>[
              {'op'=>'i32_const','arguments'=>[generator.cid('Module')],'children'=>[],'bodies'=>[],'results'=>[]},
              {'op'=>'i32_const','arguments'=>[generator.cid('Class')],'children'=>[],'bodies'=>[],'results'=>[]},
              {'op'=>'i32_and','arguments'=>[],'children'=>[
                {'op'=>'call','arguments'=>['vm_object_class_flags'],'children'=>[
                  {'op'=>'i32_load','arguments'=>[32,4],'children'=>[
                    {'op'=>'i32_wrap_i64','arguments'=>[],'children'=>[
                      {'op'=>'local_get','arguments'=>['v'],'children'=>[],'bodies'=>[],'results'=>[]}
                    ],'bodies'=>[],'results'=>[]}
                  ],'bodies'=>[],'results'=>[]}
                ],'bodies'=>[],'results'=>[]},
                {'op'=>'i32_const','arguments'=>[1],'children'=>[],'bodies'=>[],'results'=>[]}
              ],'bodies'=>[],'results'=>[]}
            ],'bodies'=>[],'results'=>[]
          }]
          found=true
          next
        end
        scan.call(node.fetch('children',[]))
        node.fetch('bodies',[]).each { |body| scan.call(body) }
       end
      end
      scan.call(nodes)
      raise ModuleIR::Invalid,'generic vm_class kind-11 branch was not found' unless found
      true
    end

    def immediate_class_arms!(body,generator)
      # vm_class first handles integer immediates, then used to collapse all
      # remaining immediates to Object's zero class. Recover Symbol and the
      # three singleton classes before that catch-all.
      catch_all=body.index do |n|
        n['op']=='if' && n.dig('children',0,'op')=='i32_or' && n.dig('bodies',0,0,'op')=='return'
      end
      raise ModuleIR::Invalid,'generic vm_class immediate catch-all missing' unless catch_all
      n=->(op,args=[],children=[]){ {'op'=>op,'arguments'=>args,'children'=>children,'bodies'=>[],'results'=>[]} }
      value=n.call('local_get',['v'])
      arms=[['Symbol','symbol_class',3],['NilClass','nil_class',0],['TrueClass','true_class',6],['FalseClass','false_class',2]].map do |name,binding,tag|
        left=name=='Symbol' ? n.call('i64_and',[],[value,n.call('i64_const',[7])]) : value
        condition=n.call('i64_eq',[],[left,n.call('i64_const',[tag])])
        n.call('if',[],[condition]).merge('bodies'=>[[n.call('return',[],[n.call('i32_const',[{'binding'=>binding}])])]])
      end
      body.unshift(*arms)
      body
    end

    def lexical_super_save!(body)
      # LexicalSuperRuntime used to append this save to the returned closure.
      index=body.rindex { |node| node['op']=='i64_extend_i32_u' && node.dig('children',0,'arguments')==['p'] }
      raise ModuleIR::Invalid,'vm_closure return pointer missing' unless index
      body.insert(index,{'op'=>'call','arguments'=>['vm_lexical_super_save'],'children'=>[
        {'op'=>'local_get','arguments'=>['p'],'children'=>[],'bodies'=>[],'results'=>[]},
        {'op'=>'call','arguments'=>['vm_lexical_super_current'],'children'=>[],'bodies'=>[],'results'=>[]}
      ],'bodies'=>[],'results'=>[]})
    end

    def native_equality_barriers!(field,generator)
      classes=generator.instance_variable_get(:@snapshot).fetch('classes')
      symbols=generator.instance_variable_get(:@symbol_ids)
      barriers=NativeEquality::OWNERS.flat_map do |name,owners|
        owners.filter_map do |owner|
          next unless classes.key?(owner) && symbols[name]
          {'op'=>'if','arguments'=>[],'children'=>[
            {'op'=>'i32_and','arguments'=>[],'children'=>[
              {'op'=>'i32_eq','arguments'=>[],'children'=>[
                {'op'=>'local_get','arguments'=>['class'],'children'=>[],'bodies'=>[],'results'=>[]},
                {'op'=>'i32_const','arguments'=>[classes.fetch(owner).fetch('id')],'children'=>[],'bodies'=>[],'results'=>[]}
              ],'bodies'=>[],'results'=>[]},
              {'op'=>'i32_eq','arguments'=>[],'children'=>[
                {'op'=>'local_get','arguments'=>['name'],'children'=>[],'bodies'=>[],'results'=>[]},
                {'op'=>'i32_const','arguments'=>[symbols.fetch(name)],'children'=>[],'bodies'=>[],'results'=>[]}
              ],'bodies'=>[],'results'=>[]}
            ],'bodies'=>[],'results'=>[]}
          ],'bodies'=>[[{'op'=>'return','arguments'=>[],'children'=>[
            {'op'=>'i32_const','arguments'=>[-1],'children'=>[],'bodies'=>[],'results'=>[]}
          ],'bodies'=>[],'results'=>[]}]],'results'=>[]}
        end
      end
      loop_node=field.fetch('body').find { |node| node['op']=='loop' && node['arguments']==['ancestry'] }
      raise ModuleIR::Invalid,'saved vm_lookup ancestry loop is missing' unless loop_node
      body=loop_node.fetch('bodies').fetch(0)
      anchor=body.index do |node|
        node['op']=='local_set' && node['arguments']==['class'] && node.dig('children',0,'op')=='call' &&
          node.dig('children',0,'arguments',0)=='vm_parent'
      end
      raise ModuleIR::Invalid,'saved vm_lookup parent step is missing' unless anchor
      body.insert(anchor,*barriers)
      field
    end

    def object_kind_condition?(node)
      return false unless node.is_a?(Hash) && node['op']=='i32_eq'
      left,right=node.fetch('children',[])
      left && right && left['op']=='i32_load' && left.dig('children',0,'op')=='i32_wrap_i64' &&
        left.dig('children',0,'children',0,'arguments',0)=='v' && right['op']=='i32_const' && right.dig('arguments',0)==11
    end
  end
end
