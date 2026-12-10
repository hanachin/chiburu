# frozen_string_literal: true
require 'digest'
require 'set'
require_relative 'constructor_receiver_flow'
module ChiburuPrototype
  # Closed straight-line effect domain, independent of initialization traces.
  # Unsupported input, branching, callbacks or metadata use the full analysis.
  class ClosedEntryEffectSlice
    SOURCE_SHA256=Digest::SHA256.file(__FILE__).hexdigest.freeze
    RECORD_KEYS=%w[id position nlocals nregs rlen clen ilen instructions catch_handlers pool symbols debug_source_maps source_location local_names children].freeze
    def initialize(snapshot)
      @s=snapshot;@records=snapshot.fetch('ireps').to_h{|r|[r.fetch('id'),r]}
      @objects=snapshot.fetch('objects').to_h{|o|[o.fetch('id'),o]}
      @self_value=Object.new;@unknown=Object.new;@executed=Set.new;@reads=[];@steps=0;@values=0
      @mro=ConstructorReceiverFlow.allocate
      @mro.instance_variable_set(:@classes,snapshot.fetch('classes'))
    end
    def reject!(reason) = raise(Unsupported,reason)
    def ancestors(owner)
      @mro.send(:constant_ancestors,owner) || reject!('unresolved method ancestry')
    end
    def lookup(name)
      ancestors(@owner).each do |owner|
        key=owner+'#'+name
        row=@s['classes'].fetch(owner)
        reject!('undefined or native alias method') if Array(row['undefined_methods']).include?(name) || (@s['method_native_aliases']||{}).key?(key)
        if (id=(@s['methods']||{})[key] || (@s['core_methods']||{})[key])
          reject!('nonpublic entry or helper') unless (@s['method_visibility']||{}).fetch(key,'public')=='public'
          reject!('separately lowered method') if (@s['aot_lookup_methods']||{}).key?(key)
          return id
        end
      end
      reject!('call would reach native or missing dispatch')
    end
    def string_hash_native!
      reject!('String is not builtin') unless @s.dig('classes','String','builtin')==true
      ancestors('String').each do |owner|
        key=owner+'#hash';row=@s['classes'].fetch(owner)
        reject!('String hash has Ruby or altered lookup') if %w[methods core_methods aot_lookup_methods method_native_aliases].any?{|map|(@s[map]||{}).key?(key)} ||
          %w[undefined_methods removed_native_methods].any?{|k|Array(row[k]).include?('hash')} ||
          (@s['method_visibility']||{}).fetch(key,'public')!='public'
      end
    end
    def saved(value,seen=Set.new)
      reject!('saved value budget') if (@values+=1)>4096
      return value if value.nil? || value==true || value==false || value.is_a?(Integer)
      reject!('unsupported saved scalar') unless value.is_a?(Hash) && value.keys==['ref']
      id=value.fetch('ref');reject!('cyclic saved data') if seen.include?(id)
      object=@objects.fetch(id);path=seen.dup.add(id)
      case object['kind']
      when 'String' then [:string,[object.fetch('bytes')].pack('H*'),:saved]
      when 'Array' then [:array,object.fetch('elements').map{|v|saved(v,path)}]
      when 'Hash' then [:hash,object.fetch('entries').map{|k,v|[saved(k,path),saved(v,path)]}]
      else reject!('saved value is callable or not primitive storage')
      end
    end
    def execute(id,args,stack=[])
      reject!('recursive or excessive entry call graph') if stack.include?(id) || stack.length>=16
      record=@records.fetch(id)
      reject!('unmodeled executable record metadata') unless (record.keys-RECORD_KEYS).empty?
      reject!('blocks or exception handlers') unless record.fetch('children').empty? && record.fetch('catch_handlers').empty?
      rows=record.fetch('instructions');reject!('invalid method envelope') unless rows.first&.fetch('op')=='ENTER' && rows.last&.fetch('op')=='RETURN'
      regs={0=>@self_value};args.each_with_index{|v,i|regs[i+1]=v}
      read=->(reg){reject!('unknown register') unless reg.is_a?(Integer) && reg.between?(0,record['nregs']-1) && regs.key?(reg);regs.fetch(reg)}
      @executed << id
      rows.each_with_index do |ins,index|
        reject!('entry operation budget') if (@steps+=1)>512
        reject!('unmodeled instruction metadata') unless (ins.keys-%w[pc op args]).empty?
        a,b,c=ins.fetch('args')
        value=case ins.fetch('op')
        when 'ENTER'
          spec=ClosureValues::PositionalEntry.decode(a)
          reject!('non-simple argument entry') unless index==0 && spec[:required]==args.length && spec.values_at(:optional,:rest,:post,:keywords,:keyword_rest).all?(&:zero?)
          next
        when 'MOVE' then read.call(b)
        when 'LOADSELF' then @self_value
        when 'LOADNIL' then nil
        when 'LOADTRUE' then true
        when 'LOADFALSE' then false
        when 'LOADI__1' then -1
        when /\ALOADI_[0-7]\z/ then ins['op'][-1].to_i
        when 'LOADI8','LOADI16','LOADI32' then b
        when 'LOADINEG' then -b
        when 'LOADL' then record.fetch('pool').fetch(b).fetch('integer')
        when 'STRING' then [:string,[record.fetch('pool').fetch(b).fetch('bytes')].pack('H*'),:literal]
        when 'GETIV'
          name=record.fetch('symbols').fetch(b);@reads << {'ivar'=>name,'object'=>@root['id']}
          saved(@root.fetch('ivars',{})[name])
        when 'ARRAY' then [:array,Array.new(b){|i|read.call(a+i)}]
        when 'ARRAY2' then [:array,Array.new(c){|i|read.call(b+i)}]
        when 'HASH'
          reject!('multiple keys require collision effects') unless b.between?(0,1)
          string_hash_native! if b==1
          pairs=Array.new(b){|i|[read.call(a+2*i),read.call(a+2*i+1)]}
          reject!('hash key may have singleton callbacks') unless pairs.all?{|k,v|k.is_a?(Array) && k[0]==:string && k[2]==:literal}
          [:hash,pairs]
        when 'SEND','SEND0','SSEND','SSEND0'
          count=ins['op'].end_with?('0') ? 0 : c
          reject!('packed or unknown arguments') unless count.is_a?(Integer) && count.between?(0,14)
          receiver=ins['op'].start_with?('SSEND') ? @self_value : read.call(a)
          reject!('unresolved runtime receiver') unless receiver.equal?(@self_value)
          values=Array.new(count){|i|read.call(a+i+1)}
          result=execute(lookup(record.fetch('symbols').fetch(b)),values,stack+[id])
          regs.delete_if{|reg,_|reg>=a};result
        when 'RETURN'
          reject!('early return') unless index==rows.length-1
          return read.call(a)
        else reject!('unsupported value/control operation '+ins['op'])
        end
        reject!('invalid destination') unless a.is_a?(Integer) && a.between?(0,record['nregs']-1)
        regs[a]=value
      end
    end
    def prove
      reject!('saved callable or continuation') if @objects.values.any?{|o|%w[Closure NativeProc Enumerator Frame CallFrame Continuation].include?(o['kind']) || o.key?('method_value')}
      reject!('saved method closures') unless @s.fetch('method_closures',{}).empty?
      @root=@objects.fetch(@s.fetch('root_app_id'));reject!('entry is not an instance') unless @root['kind']=='Instance'
      @owner=@root['singleton_class'] || @root.fetch('class')
      result=execute(lookup('call'),[@unknown])
      reject!('entry response shape') unless result.is_a?(Array) && result[0]==:array && result[1].size==3
      status,headers,body=result[1]
      text=->(v){v.is_a?(Array) && v[0]==:string && v[1].dup.force_encoding(Encoding::UTF_8).valid_encoding?}
      reject!('entry response data') unless status.is_a?(Integer) && status.between?(100,599) &&
        headers.is_a?(Array) && headers[0]==:hash && headers[1].length<=1 && headers[1].all?{|k,v|text.call(k)&&text.call(v)} &&
        body.is_a?(Array) && body[0]==:array && body[1].all?{|v|text.call(v)}
      {'supported'=>true,'executed_ireps'=>@executed.to_a.sort,'saved_reads'=>@reads.uniq,
        'effects'=>{'ruby_native_calls'=>false},'domain'=>'closed straight-line exact-self entry graph','deletion_authority'=>false}
    rescue StandardError,SystemStackError => error
      {'supported'=>false,'reason'=>"#{error.class}: #{error.message}",'deletion_authority'=>false}
    end
  end
end
