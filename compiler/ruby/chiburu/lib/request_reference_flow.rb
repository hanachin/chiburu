# frozen_string_literal: true
module ChiburuPrototype
  # Capability discovery only. The backend still proves identities and effects.
  module RequestReferenceFlow
    def self.get(hash, key)
      hash.key?(key) ? hash[key] : hash[key.to_sym]
    end
    def self.needed?(records, methods, classes)
      root=methods['App#call'];return false unless root
      seen={};queue=[root]
      until queue.empty?
        id=queue.shift;next if seen[id];seen[id]=true
        record=records.fetch(id);list=get(record,'instructions');symbols=get(record,'symbols')
        list.each do |ins|
          op=get(ins,'op');args=get(ins,'args')
          if %w[SEND SEND0].include?(op) && symbols[args[1]]=='new'
            constants=list.select{|prior|get(prior,'pc')<get(ins,'pc') && get(prior,'op')=='GETCONST'}
            return true if constants.any?{|prior|name=symbols[get(prior,'args')[1]];classes.key?(name) && !%w[RuntimeError ArgumentError LocalJumpError StandardError Exception Proc].include?(name)}
          end
          if %w[SSEND SSEND0].include?(op)
            target=methods["App##{symbols[args[1]]}"];queue<<target if target
            if target && op=='SSEND' && args[2]>0
              return true if list.any?{|prior|get(prior,'pc')<get(ins,'pc') && %w[ARRAY ARRAY2 HASH].include?(get(prior,'op'))}
            end
          end
          if id!=root && op=='RETURN'
            return true if list.any?{|prior|get(prior,'pc')<get(ins,'pc') && %w[ARRAY ARRAY2 HASH].include?(get(prior,'op')) && get(prior,'args')[0]==args[0]}
          end
        end
      end
      false
    end
  end
end
