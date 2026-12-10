# frozen_string_literal: true
module ChiburuPrototype
  # Normal-return contracts for the pinned Ruby core. Only used when no user
  # definition shadows a core class API; dynamic definition already rejects
  # the closed-world proof. Bodies and their dependencies are still analyzed.
  module CoreReturnFacts
    def sealed_core_return(key)
      core=@snapshot.fetch('core_methods',{})
      return unless core[key]==@methods[key]
      unless defined?(@sealed_core_available)
        owners=core.keys.map{|k|k.split('#',2).first}.uniq
        @sealed_core_available=!@methods.any?{|k,id|owners.include?(k.split('#',2).first) && core[k]!=id}
      end
      return unless @sealed_core_available
      case key
      when 'String#<<','String#concat','String#b','Array#pack','Object#__pack_codec'
        atom('String')
      when 'Object#__pack_specs'
        fields=[atom('String'),atom('Integer'),union(atom('TrueClass'),atom('FalseClass')),union(atom('TrueClass'),atom('FalseClass')),atom('Integer'),union(atom('TrueClass'),atom('FalseClass')),union(atom('TrueClass'),atom('FalseClass'))]
        spec=array_value('core-pack-spec',fields.reduce(bottom){|a,b|union(a,b)},fields:fields)
        array_value('core-pack-specs',spec)
      when 'String#unpack'
        specialized=Array(@snapshot.dig('pack_format_specialization','changes')).find{|c|c['method']==key}
        if specialized
          element=bottom
          specialized.fetch('specs',[specialized['spec']]).each do |spec|
            element=union(element,atom(spec[4]==0 ? 'String' : spec[5] ? 'Float' : 'Integer'))
            element=union(element,atom('NilClass')) if spec[4]>0 && !spec[2]
          end
          return array_value('core-unpack-result',element)
        end
        array_value('core-unpack-result',%w[String Integer Float NilClass].map{|c|atom(c)}.reduce(bottom){|a,b|union(a,b)})
      end
    end
  end
end
