# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    alias_method :resolve_before_binary_integer, :resolve_scalar_send!
    def resolve_scalar_send!(record,ins,state)
      a=ins['args'][0]
      candidate=ins['op']=='SEND' && ins['args'][2]==2 && symbol(record,ins['args'][1])=='__vm_pack_integer'
      if ins['op']=='APPPACKINTEGER' || (candidate && !instance_method_lookup('Integer','__vm_pack_integer'))
        if state.dig(a,0)&.atoms==[:integer] && state.dig(a+1,0)&.atoms==[:integer]
          widths=common_literal_indices(record,a+1,ins['pc'])
          if widths && widths.one? && [1,2,4,8].include?(widths.first)
            ins['op']='APPPACKINTEGER';ins['binary_width']=widths.first
            @binary_integer_aot=true;@binary_integer_store_aot=true
            return
          end
        end
        raise Unsupported,'integer codec requires exact Integer receiver and constant valid width' if ins['op']=='APPPACKINTEGER'
      end
      unpack=ins['op']=='SEND' && ins['args'][2]==4 && symbol(record,ins['args'][1])=='__vm_unpack_integer'
      if ins['op']=='APPUNPACKINTEGER' || (unpack && !instance_method_lookup('String','__vm_unpack_integer'))
        proof=binary_integer_unpack_proof(record,ins,state)
        if proof
          ins['op']='APPUNPACKINTEGER';ins['binary_unpack']=proof
          @binary_integer_aot=true;@binary_integer_load_aot=true
          return
        end
        raise Unsupported,'integer unpack requires fresh literal String and proven bounds' if ins['op']=='APPUNPACKINTEGER'
      end
      resolve_before_binary_integer(record,ins,state)
    end
    def binary_integer_unpack_proof(record,ins,state)
      a=ins['args'][0]
      return unless state.dig(a,0)&.atoms==[:string] && state.dig(a+1,0)&.atoms==[:integer] && state.dig(a+2,0)&.atoms==[:integer]
      if %w[String#unpack String#unpack1].include?(record['aot_codec_method'])
        widths=common_literal_indices(record,a+2,ins['pc'])
        return {'dynamic_offset'=>true,'width'=>widths.first,'proof'=>'pinned Ruby numeric loop bounds check'} if widths&.one? && [1,2,4,8].include?(widths.first)
      end
      return unless record.fetch('catch_handlers',[]).empty?
      offsets=common_literal_indices(record,a+1,ins['pc']);widths=common_literal_indices(record,a+2,ins['pc'])
      return unless offsets&.one? && widths&.one? && [1,2,4,8].include?(widths.first)
      defs=app_reaching_reference_definitions(record,a,ins['pc'])
      return unless defs.one? && defs.first && defs.first['op']=='STRING'
      literal=defs.first
      between=instructions(record).select{|i|i['pc']>literal['pc'] && i['pc']<ins['pc']}
      return unless between.all?{|i|i['op'].start_with?('LOADI') || %w[LOADINEG LOADTRUE LOADFALSE LOADNIL STRING MOVE].include?(i['op'])}
      size=[pool(record,literal['args'][1])].pack('H*').bytesize
      offset=offsets.first;width=widths.first
      return unless offset>=0 && offset+width<=size
      {'offset'=>offset,'width'=>width,'bytes'=>size}
    end
    alias_method :prune_before_binary_integer, :prune_runtime
    def prune_runtime(wat)
      wat=prune_before_binary_integer(wat)
      return wat unless @binary_integer_aot
      # Identical byte kernel to the VM; no interpreter or RITE is embedded.
      require_relative 'string_numeric_native_ir' unless defined?(StringNumericNativeIR)
      selected=[]
      selected<<'binary_integer_store' if @binary_integer_store_aot
      selected<<'binary_integer_load' if @binary_integer_load_aot
      kernel=StringNumericNativeIR.write_fields('binary_integer_kernel', functions: selected)
      adapters=[]
      adapters<<'aot_pack_integer' if @binary_integer_store_aot
      adapter=StringNumericNativeIR.folded_function_fields('folded_binary_integer_aot_adapters', functions: adapters)
      wat.insert(wat.rindex(')'),kernel+adapter)
      wat
    end
  end
end
