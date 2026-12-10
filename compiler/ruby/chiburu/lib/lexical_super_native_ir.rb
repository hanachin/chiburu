# frozen_string_literal: true
require_relative 'native_folded_recipe_ir'
module ChiburuPrototype
  module LexicalSuperNativeIR
    module_function

    def ir_node(op,arguments:[],children:[],bodies:[],results:[])
      {'op'=>op.to_s,'arguments'=>arguments,'children'=>children,'bodies'=>bodies,'results'=>results}
    end
    def ir_lit(type,value) = ir_node("#{type}_const",arguments:[Integer(value)])
    def ir_get(name) = ir_node('local_get',arguments:[name.to_s])
    def ir_bin(op,left,right) = ir_node(op,children:[left,right])
    def ir_call(name,*args) = ir_node('call',arguments:[name.to_s],children:args)
    def ir_set(name,value) = ir_node('local_set',arguments:[name.to_s],children:[value])
    def ir_load(op,address,offset=0,alignment=4) = ir_node(op,arguments:[offset,alignment],children:[address])
    def ir_return(value) = ir_node('return',children:[value])
    def ir_if(condition,body) = ir_node('if',children:[condition],bodies:[body])

    def helper_fields(snapshot:,offsets:,symbols:)
      saved=snapshot.fetch('objects',[]).filter_map do |object|
        next unless object['kind']=='Closure'
        entry=object['defined_super_method_entry'];name=object['defined_super_method_name']
        next if entry.nil? && name.nil?
        raise Unsupported,'malformed saved lexical super identity' unless entry.is_a?(String) && name.is_a?(String)
        owner=snapshot.dig('classes',entry.split('#',2).first,'id')
        selector=symbols[name];address=offsets[object['id']]
        raise Unsupported,'unresolved saved lexical super identity' unless owner && selector && address
        ir_if(ir_bin(:i32_eq,ir_get('p'),ir_lit(:i32,address)),[ir_return(ir_lit(:i64,owner | (selector<<32)))])
      end
      global={'kind'=>'global','id'=>'vm_lexical_super_entries','type'=>'i32','mutable'=>true,'value'=>0}
      current={'kind'=>'function','id'=>'vm_lexical_super_current','params'=>[],'results'=>['i64'],'locals'=>[],'exports'=>[],
        'body'=>[ir_bin(:i64_or,
          ir_node(:i64_extend_i32_u,children:[ir_node('global_get',arguments:['vm_method_owner'])]),
          ir_node(:i64_shl,children:[ir_node(:i64_extend_i32_u,children:[ir_node('global_get',arguments:['vm_method_name'])]),ir_lit(:i64,32)]))]}
      restore={'kind'=>'function','id'=>'vm_lexical_super_restore','params'=>[['identity','i64']],'results'=>[],'locals'=>[],'exports'=>[],
        'body'=>[
          ir_node('global_set',arguments:['vm_method_owner'],children:[ir_node(:i32_wrap_i64,children:[ir_get('identity')])]),
          ir_node('global_set',arguments:['vm_method_name'],children:[ir_node(:i32_wrap_i64,children:[ir_node(:i64_shr_u,children:[ir_get('identity'),ir_lit(:i64,32)])])])
        ]}
      save={'kind'=>'function','id'=>'vm_lexical_super_save','params'=>[['p','i32'],['identity','i64']],'results'=>[],'locals'=>[['entry','i32']],'exports'=>[],
        'body'=>[
          ir_set('entry',ir_call('alloc',ir_lit(:i32,16))),
          ir_node('i32_store',arguments:[0,4],children:[ir_get('entry'),ir_node('global_get',arguments:['vm_lexical_super_entries'])]),
          ir_node('i32_store',arguments:[4,4],children:[ir_get('entry'),ir_get('p')]),
          ir_node('i64_store',arguments:[8,8],children:[ir_get('entry'),ir_get('identity')]),
          ir_node('global_set',arguments:['vm_lexical_super_entries'],children:[ir_get('entry')])
        ]}
      loop=ir_node('block',arguments:['done'],bodies:[[
        ir_node('loop',arguments:['scan'],bodies:[[
          ir_node('br_if',arguments:['done'],children:[ir_node('i32_eqz',children:[ir_get('entry')])]),
          ir_if(ir_bin(:i32_eq,ir_load(:i32_load,ir_get('entry'),4),ir_get('p')),[ir_return(ir_load(:i64_load,ir_get('entry'),8,8))]),
          ir_set('entry',ir_load(:i32_load,ir_get('entry'))),ir_node('br',arguments:['scan'])
        ]])
      ]])
      get={'kind'=>'function','id'=>'vm_lexical_super_get','params'=>[['p','i32']],'results'=>['i64'],'locals'=>[['entry','i32']],'exports'=>[],
        'body'=>[*saved,ir_set('entry',ir_node('global_get',arguments:['vm_lexical_super_entries'])),loop,ir_lit(:i64,0)]}
      enter={'kind'=>'function','id'=>'vm_lexical_super_enter','params'=>[['p','i32']],'results'=>['i64'],'locals'=>[['old','i64']],'exports'=>[],
        'body'=>[ir_set('old',ir_call('vm_lexical_super_current')),
          ir_call('vm_lexical_super_restore',ir_call('vm_lexical_super_get',ir_get('p'))),ir_get('old')]}
      ModuleIR::NativeFoldedRecipeIR::Template.new({'schema'=>'chiburu.native-folded-ir','version'=>1,'fields'=>[global,current,restore,save,get,enter]}).bind.write_fields
    end
  end
end
