# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    alias_method :resolve_before_base64_codec, :resolve_scalar_send!
    def resolve_scalar_send!(record,ins,state)
      a=ins['args'][0]
      name=%w[SEND SEND0].include?(ins['op']) && symbol(record,ins['args'][1])
      mode=ins['base64_mode'] || {'__vm_base64_encode_lines'=>'lines','__vm_base64_encode'=>'encode','__vm_base64_decode_text'=>'decode','__vm_base64_decode_end'=>'end'}[name]
      if mode && (ins['op']=='APPBASE64' || !instance_method_lookup('String',name))
        argc=ins['op']=='SEND0' ? 0 : ins['args'][2]
        valid=mode=='encode' ? argc==0 : argc==1 && state.dig(a+1,0)&.atoms==[:integer]
        if valid && state.dig(a,0)&.atoms==[:string]
          offsets=mode!='encode' && common_literal_indices(record,a+1,ins['pc'])
          if mode=='encode' || (mode=='lines' && offsets&.one? && (1..1048520).cover?(offsets.first)) || (mode!='lines' && offsets==[0]) || %w[String#unpack String#unpack1].include?(record['aot_codec_method'])
            ins['op']='APPBASE64';ins['base64_mode']=mode;@base64_aot=true
            (@base64_aot_modes ||= Set.new)<<mode
            return
          end
        end
      end
      resolve_before_base64_codec(record,ins,state)
    end
    alias_method :prune_before_base64_codec, :prune_runtime
    def prune_runtime(wat)
      wat=prune_before_base64_codec(wat)
      return wat unless @base64_aot
      require_relative 'string_numeric_native_ir' unless defined?(StringNumericNativeIR)
      needed=[]
      needed+=%w[base64_digit base64_encode] if (@base64_aot_modes & Set['encode','lines']).any?
      needed+=%w[base64_encode_lines] if @base64_aot_modes.include?('lines')
      needed+=%w[base64_value base64_decode base64_binary] if @base64_aot_modes.include?('decode')
      needed+=%w[base64_end] if @base64_aot_modes.include?('end')
      kernel=StringNumericNativeIR.write_fields('base64_kernel', functions: needed)
      adapters=[]
      adapters<<'aot_base64_encode' if @base64_aot_modes.include?('encode')
      adapters<<'aot_base64_lines' if @base64_aot_modes.include?('lines')
      adapters<<'aot_base64_decode' if @base64_aot_modes.include?('decode')
      adapters<<'aot_base64_end' if @base64_aot_modes.include?('end')
      adapter=StringNumericNativeIR.folded_function_fields('folded_base64_aot_adapters', functions: adapters)
      wat.insert(wat.rindex(')'),kernel+adapter)
      wat
    end
  end
end
