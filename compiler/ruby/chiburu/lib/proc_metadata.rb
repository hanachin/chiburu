# frozen_string_literal: true
require_relative 'closure_values'
module ChiburuPrototype
  module ProcMetadata
    def self.inspect_signature(record)
      parameters(record,true).map do |kind,name|
        label=name ? name.to_s : '_'
        case kind
        when :req then label
        when :opt then label+'=...'
        when :rest then '*'+(name ? label : '')
        when :keyreq then label+':'
        when :key then label+': ...'
        when :keyrest then '**'+(name ? label : '')
        when :block then '&'+(name ? label : '')
        end
      end.join(', ')
    end

    def self.spec(record)
      if record['method_proc_forwarding'] && record['method_proc_source_aspec']
        return ClosureValues::PositionalEntry.decode(record['method_proc_source_aspec'])
      end
      if record['runtime_proc_entry'] && (aspec=record.dig('packed_rest_entry','source_aspec'))
        return ClosureValues::PositionalEntry.decode(aspec)
      end
      instructions=record.fetch('instructions'){record.fetch(:instructions)}
      first=instructions.first
      ClosureValues::PositionalEntry.decode(first.fetch('args'){first.fetch(:args)}.first)
    end
    def self.arity(record, strict)
      return -1 if record['curried_proc'] || record[:curried_proc]
      s=spec(record);keys=keyword_parameters(record);minimum=s[:required]+s[:post]+(keys.any?{|kind,_|kind==:keyreq} ? 1 : 0)
      optional_keys=keys.any?{|kind,_|kind==:key}
      variable=s[:rest]>0 || (strict && (s[:optional]>0 || (minimum==s[:required]+s[:post] && (optional_keys || s[:keyword_rest]>0))))
      variable ? -minimum-1 : minimum
    end
    def self.keyword_parameters(record)
      read=->(value,key){value.fetch(key.to_s){value.fetch(key.to_sym)}}
      instructions=read.call(record,:instructions);symbols=read.call(record,:symbols)
      optional=instructions.select{|ins|read.call(ins,:op)=='KEY_P'}.map{|ins|symbols.fetch(read.call(ins,:args)[1])}
      instructions.select{|ins|read.call(ins,:op)=='KARG'}.map do |ins|
        name=symbols.fetch(read.call(ins,:args)[1]);[optional.include?(name) ? :key : :keyreq,name.to_sym]
      end.uniq
    end
    def self.parameters(record, strict)
      return [[:rest]] if record['curried_proc'] || record[:curried_proc]
      s=spec(record);names=record['local_names'] || record[:local_names]
      raise Unsupported,'Proc parameter names require RITE LVAR metadata' unless names
      result=[];index=0
      [[:required,strict ? :req : :opt],[:optional,:opt],[:rest,:rest],[:post,strict ? :req : :opt]].each do |field,kind|
        s[field].times do
          name=names[index];index+=1
          result << (name ? [kind,name.to_sym] : [kind])
        end
      end
      result.concat(keyword_parameters(record))
      if s[:keyword_rest]>0
        name=names[index];result << (name ? [:keyrest,name.to_sym] : [:keyrest])
      end
      index+=2 if s[:keywords]>0 || s[:keyword_rest]>0
      if s[:block]>0
        # mrbc reserves an unnamed keyword dictionary slot before &block.
        name=names[index..].compact.first
        result << (name ? [:block,name.to_sym] : [:block])
      end
      result
    end
  end
end
