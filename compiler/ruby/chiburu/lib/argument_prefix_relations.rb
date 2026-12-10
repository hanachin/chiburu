# frozen_string_literal: true
require 'json'
require 'set'
require_relative 'method_entry_name_flow'
require_relative 'positional_sequence'
module ChiburuPrototype
  # A bounded positional prefix. It never reads a second name from the first
  # slot and never treats unknown length as an empty tail.
  module ArgumentPrefixRelations
    DECLARATION={'schema'=>'argument-prefix-relations-v1','slots'=>2,
      'facts'=>'immutable Symbol names and positional presence',
      'failed_selector'=>'prepend failed selector; original argument[0] becomes argument[1]',
      'native_send'=>'drop argument[0]; argument[1] becomes target argument[0]',
      'join'=>'join each position independently; disagreeing presence is unknown',
      'keywords'=>'absence survives a no-keyword call or a separate keyword-rest formal only',
      'unknown'=>'retain unknown slots; never infer one position from another'}.freeze
    module_function
    # Fixed, bounded transfer semantics. No duplicate JSON policy is needed.
    def reviewed? = true
    def symbol(value)
      return unless value.is_a?(MethodEntryNameFlow::SymbolNameSet)
      names=value.names
      return unless names.is_a?(Set) && !names.empty? && names.length<=16 &&
        names.all? { |n| n.is_a?(String) && !n.empty? && n.valid_encoding? }
      MethodEntryNameFlow::SymbolNameSet.new(names:Set.new(names.map { |n| n.dup.freeze }).freeze).freeze
    end
    def slot(names,present)
      {'names'=>present==true ? symbol(names) : nil,'present'=>[true,false].include?(present) ? present : nil}
    end
    def following(context)
      return unless context.is_a?(Hash) && context['following'].is_a?(Hash)
      slot(context['following']['names'],context['following']['present'])
    end
    def fixed(record,instruction,state,offset:0)
      return unless reviewed? && record.is_a?(Hash) && instruction.is_a?(Hash) &&
        %w[SEND SEND0 SSEND SSEND0].include?(instruction['op']) &&
        !instruction.key?('core_operation') && !instruction.key?('core_fixed')
      args=instruction['args']; nregs=record['nregs']; symbols=record['symbols']
      zero=%w[SEND0 SSEND0].include?(instruction['op'])
      return unless args.is_a?(Array) && args.length==(zero ? 2 : 3) &&
        args.all? { |v| v.is_a?(Integer) && v>=0 } && nregs.is_a?(Integer) &&
        args[0]<nregs && symbols.is_a?(Array) && args[1]<symbols.length && symbols[args[1]].is_a?(String)
      encoded=zero ? 0 : args[2];return unless encoded.between?(0,255)
      count=encoded & 15;kw=encoded>>4
      return if count==15 || kw!=0 || !offset.is_a?(Integer) || offset<0 || offset>count
      return unless args[0]+count<nregs
      left=count-offset
      out=slot(state.is_a?(Hash) && state[args[0]+1+offset],left>0)
      out['following']=slot(state.is_a?(Hash) && state[args[0]+2+offset],left>1)
      out['keywords']='none';out
    rescue StandardError
      nil
    end
    def from_array(prefix,keywords:)
      return unless reviewed? && prefix.respond_to?(:has_first) && prefix.respond_to?(:second_present)
      out=slot(prefix.first_names,prefix.has_first)
      out['following']=slot(prefix.second_names,prefix.second_present)
      out['keywords']=keywords;out
    end
    def drop_selector(prefix,keywords:)
      return unless reviewed? && prefix.respond_to?(:second_present)
      out=slot(prefix.second_names,prefix.second_present)
      out['keywords']=keywords;out
    end
    def prepend(name_context,original)
      return name_context unless reviewed? && name_context.is_a?(Hash) && original.is_a?(Hash)
      out=name_context.dup
      out['following']=slot(original['names'],original['present'])
      out['keywords']=original['keywords']=='none' ? 'none' : 'possible'
      sequence=original['positional_sequence']
      out['positional_sequence']=sequence.prepend({'non_classref'=>true}) if sequence.is_a?(PositionalSequence)
      out['argument_type_binding']='fixed_call' if original['argument_type_binding']=='fixed_call'
      out
    end
    def tail_signature(context)
      f=following(context)
      return nil unless f || context.is_a?(Hash) && context.key?('keywords')
      names=f && f['names']; [context['keywords'],f && f['present'],names && names.names.to_a.sort]
    end
    def tail_partition(context)
      f=following(context)
      [context.is_a?(Hash) && context['keywords'],f && f['present'],f && f['names'] ? :symbols : :unknown]
    end
    def tail_compatible?(a,b)
      return false unless tail_partition(a)==tail_partition(b)
      x=following(a);y=following(b);xs=x && x['names'];ys=y && y['names']
      return true unless xs || ys
      xs && ys && (xs.names|ys.names).length<=16
    end
    def attach_join(out,a,b)
      return out unless out.is_a?(Hash)
      x=following(a);y=following(b)
      if x && y
        present=x['present']==y['present'] ? x['present'] : nil
        names=nil
        if present==true && x['names'] && y['names']
          joined=x['names'].names|y['names'].names
          names=MethodEntryNameFlow::SymbolNameSet.new(names:joined.freeze).freeze if joined.length<=16
        end
        out['following']=slot(names,present)
      end
      out['keywords']=a['keywords']==b['keywords'] ? a['keywords'] : 'possible' if a.key?('keywords') || b.key?('keywords')
      out
    end
  end
end
