# frozen_string_literal: true
module ChiburuWIT
  module WireIR
    module_function
    def n(op,*args,children:[],bodies:[])
      {'op'=>op.to_s,'arguments'=>args,'children'=>children,'bodies'=>bodies}
    end
    def get(name)=n(:local_get,name)
    def c(value)=n(:i32_const,value)
    def c64(value)=n(:i64_const,value)
    def call(id,*args)=n(:call,id,children:args)
    def set(id,value)=n(:local_set,id,children:[value])
    def load(value,offset=0)=n(:i32_load,offset,4,children:[value])
    def ret(*args)=n(:return,children:args)
    def branch(cond,body)=n(:if,children:[cond],bodies:[body])
    def function(id,params,results,locals,body,exports=[])
      IR::AssemblyField.new(:native,{'kind'=>'function','id'=>id,'params'=>params,'results'=>results,'locals'=>locals,'body'=>body,'exports'=>exports})
    end
    def host_exception(gen,message)
      return call('new_exception',message) unless gen.instance_variable_get(:@wit_extend_linked_core)
      call('vm_exception_new',c(gen.send(:cid,'RuntimeError')),message,c(1),c64(0),c64(0))
    end

    def apply(fields,operations,gen)
      # The output ABI exposes bytes only. Raw Ruby constructors and app_call
      # stay private; allocator and memory are the only Host write surface.
      assembly=IR::Assembly.new(fields)
      raw=assembly.exports.fetch('app_call').id
      fields=fields.reject{|f|f.style==:import && f.definition.import[0]=='__wit_codegen'}
      fields=fields.map do |f|
        next f unless f.style==:native && f.value.key?('exports')
        keep=f.value['exports'].select{|x|x=='alloc_input'}
        id=f.definition.id==raw ? 'wit_raw_app' : f.value['id']
        next f if f.options.empty? && keep==f.value['exports'] && id==f.value['id'] &&
          defined?(ChiburuPrototype::DefinitionOriginIR) && ChiburuPrototype::DefinitionOriginIR.owned_definition?(f)
        IR::AssemblyField.new(:native,f.value.merge('exports'=>keep,'id'=>id))
      end
      (gen.instance_variable_get(:@wit_native_codec) ? [] : operations).each do |op|
        bad=ret(c(1),call('vm_error',c(gen.send(:type_error_class))),c64(0))
        body=[set('p',n(:i32_wrap_i64,children:[get('value')])),
          branch(n(:i32_or,children:[n(:i64_ne,children:[n(:i64_and,children:[get('value'),c64(7)]),c64(0)]),n(:i32_eqz,children:[get('p')])]),[bad]),
          branch(n(:i32_ne,children:[load(get('p')),c(1)]),[bad]),
          call(op['id'],call('vm_string_data_p',get('p')),load(get('p'),32)),
          n(:local_set,'length'),n(:local_set,'p'),n(:local_set,'status'),
          branch(n(:i32_gt_u,children:[get('length'),c(1048576)]),[n(:unreachable)]),
          branch(n(:i64_gt_u,children:[n(:i64_add,children:[n(:i64_extend_i32_u,children:[get('p')]),n(:i64_extend_i32_u,children:[get('length')])]),n(:i64_mul,children:[n(:i64_extend_i32_u,children:[n(:memory_size)]),c64(65536)])]),[n(:unreachable)]),
          set('value',call('string_copy',get('p'),get('length'))),
          branch(n(:i32_eq,children:[get('status'),c(1)]),[ret(c(1),host_exception(gen,get('value')),c64(0))]),
          branch(n(:i32_ne,children:[get('status'),c(0)]),[n(:unreachable)]),
          ret(c(0),get('value'),c64(0))]
        fields << function(op['id']+'_guest',[['value','i64']],%w[i32 i64 i64],[['p','i32'],['length','i32'],['status','i32']],body)
      end
      fields << IR::AssemblyField.new(:global,IR::Global.new(id:'wit_entry_used',type: :i32,mutable:true,value:0))
      exception=[]
      if gen.instance_variable_get(:@wit_reference_exceptions)
        %w[wit_reference_error_ptr wit_reference_error_len].each do |id|
          fields << IR::AssemblyField.new(:global,IR::Global.new(id:id,type: :i32,mutable:true,value:0),exports:[id])
        end
        exception << branch(n(:i32_and,children:[n(:i32_eq,children:[get('status'),c(1)]),
          n(:i32_eq,children:[call('vm_kind',get('value')),c(7)])]),[
          set('pointer',n(:i32_wrap_i64,children:[call('vm_exception_inspect',get('value'))])),
          branch(n(:i32_le_u,children:[load(get('pointer'),32),c(1048576)]),[
            n(:global_set,'wit_reference_error_ptr',children:[call('vm_string_data_p',get('pointer'))]),
            n(:global_set,'wit_reference_error_len',children:[load(get('pointer'),32)])])])
      end
      body=[branch(n(:global_get,'wit_entry_used'),[ret(c(1),c(0),c(0))]),n(:global_set,'wit_entry_used',children:[c(1)]),
        branch(n(:i32_gt_u,children:[get('length'),c(1048576)]),[ret(c(1),c(0),c(0))]),
        call('wit_raw_app',call('string_copy',get('pointer'),get('length'))),
        n(:local_set,'target'),n(:local_set,'value'),n(:local_set,'status'),*exception,
        branch(n(:i32_ne,children:[get('status'),c(0)]),[ret(c(1),c(0),c(0))]),
        branch(n(:i64_ne,children:[get('target'),c64(0)]),[ret(c(1),c(0),c(0))]),
        set('pointer',n(:i32_wrap_i64,children:[get('value')])),
        branch(n(:i32_or,children:[n(:i64_ne,children:[n(:i64_and,children:[get('value'),c64(7)]),c64(0)]),n(:i32_eqz,children:[get('pointer')])]),[ret(c(1),c(0),c(0))]),
        branch(n(:i32_ne,children:[load(get('pointer')),c(1)]),[ret(c(1),c(0),c(0))]),
        ret(c(0),call('vm_string_data_p',get('pointer')),load(get('pointer'),32))]
      fields << function('wit_entry',[['pointer','i32'],['length','i32']],%w[i32 i32 i32],[['status','i32'],['value','i64'],['target','i64']],body,['wit_call'])
      fields
    end
  end
end
