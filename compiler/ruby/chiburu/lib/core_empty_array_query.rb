# frozen_string_literal: true
require_relative 'receiver_dispatch_context'
module ChiburuPrototype
  # Structural proofs for the shipped Ruby implementations, not a promise
  # attached to a method name. No body, callback, or exception is deleted here.
  class CoreEmptyArrayQuery
    ANY = [
      ['ENTER',8193],['JMP',3],['JMP',3],['GETCONST',1,0],['MOVE',3,2],
      ['GETCONST',4,0],['MOVE',5,1],['SEND',4,4,1],['SEND0',4,2],['JMPNOT',4,10],
      ['BLOCK',5,0],['SSENDB',4,3,0],['JMP',24],['MOVE',4,3],['JMPNOT',4,10],
      ['BLOCK',5,1],['SSENDB',4,3,0],['JMP',7],['BLOCK',5,2],['SSENDB',4,3,0],['RETFALSE']].freeze
    EACH = [
      ['ENTER',0],['SSEND0',3,5],['JMPIF',3,9],['LOADSYM',4,1],['SSEND',3,2,1],
      ['RETURN',3],['LOADI_0',2],['MOVE',3,2],['SSEND0',4,6],['LT',3],['JMPNOT',3,22],
      ['NOP'],['MOVE',5,2],['SSEND',4,7,1],['BLKPUSH',3,0],['BLKCALL',3,1],
      ['ADDILV',2,3,1],['JMP',65502],['RETSELF']].freeze
    def initialize(snapshot)
      @s=snapshot; @context=ReceiverDispatchContext.new(snapshot)
      @records=snapshot.fetch('ireps').to_h { |r|[r['id'],r] }
    end
    def supported?
      return false unless @context.metadata_complete?
      any=sole_core('Array','any?','Enumerable#any?')
      each=sole_core('Array','each','Array#each')
      return false unless shape?(any,ANY,%w[NONE __core_identity ! each equal?],{7=>'__core_identity'},3) &&
        shape?(each,EACH,%w[__core_block_given each to_enum __core_array_length __core_array_get block_given? length []],
          {1=>'__core_block_given',8=>'__core_array_length',13=>'__core_array_get'},0)
      return false unless @s.dig('classes','Enumerable','constants').is_a?(Hash) &&
        @s['classes']['Enumerable']['constants'].key?('NONE')
      value=@s['classes']['Enumerable']['constants']['NONE']
      return false unless value.is_a?(Hash) && value['ref'].is_a?(Integer) &&
        @s.fetch('objects',[]).any? { |o|o['id']==value['ref'] }
      loader=@s['source_loader'];return false unless loader.nil? || loader.is_a?(Hash)
      autoloads=loader.is_a?(Hash) && loader.key?('autoloads') ? loader['autoloads'] : @s.fetch('autoloads',[])
      return false unless autoloads.is_a?(Array) && autoloads.all? do |row|
        row.is_a?(Hash) && row['owner'].is_a?(String) && row['name'].is_a?(String) && row['name']!='NONE'
      end
      return false unless %w[TrueClass FalseClass].all? { |name| absent?(name,'!') } && integer_less_native?
      # No closure-backed replacement can borrow the shipped lexical owner.
      closures=@s.fetch('method_closures',{})
      closures.is_a?(Hash) && %w[Enumerable#any? Array#each].none? { |key|closures.key?(key) }
    rescue StandardError, SystemStackError
      false
    end
    private
    def shape?(record, ops, symbols, core, child_count)
      pcs = child_count==3 ? [0,4,7,10,13,16,19,22,26,29,33,36,40,43,46,50,53,57,60,63,67] :
        [0,4,7,11,14,18,20,22,25,28,30,34,35,38,42,46,49,53,56]
      record && record['catch_handlers']==[] && record['children'].length==child_count &&
        record['ilen']==pcs.last+1 && record['instructions'].map { |i|i['pc'] }==pcs &&
        record['nregs']>=7 && record['nlocals']==(child_count==3 ? 4 : 3) &&
        record['symbols']==symbols && record['instructions'].map { |i|[i['op'],*i['args']] }==ops &&
        record['instructions'].each_with_index.all? do |i,n|
          !i.key?('core_fixed') && i['core_operation']==core[n]
        end
    end
    def rows(owner, selector)
      owners=@context.send(:owner_closure,owner); return unless owners
      %w[methods core_methods method_native_aliases].flat_map do |field|
        table=@s.fetch(field,{}); return unless table.is_a?(Hash)
        table.filter_map do |key,id|
          return unless key.is_a?(String) && key.include?('#')
          [field,key,id] if owners.include?(key.split('#',2)[0]) && key.split('#',2)[1]==selector
        end
      end.tap do
        owners.each do |name|
          row=@s['classes'][name]
          %w[undefined_methods removed_native_methods].each do |field|
            names=row.fetch(field,[]);return unless names.is_a?(Array) && !names.include?(selector)
          end
        end
      end
    end
    def absent?(owner, selector) = rows(owner,selector)==[]
    def integer_less_native?
      row=@s.dig('classes','Integer')
      return false unless row && row['builtin']==true && row.fetch('prepends',[])==[]
      found=rows('Integer','<'); return false unless found
      # The reviewed runtime checks Integer's native barrier before its
      # included Comparable fallback. An own/prepended replacement is refused.
      found.all? { |_field,key,id|key=='Comparable#<' && @s.fetch('core_methods',{})[key]==id }
    end
    def sole_core(owner, selector, mapping)
      found=rows(owner,selector)
      id=@s.fetch('core_methods',{})[mapping]
      return unless id && found && !found.empty? && found.all? { |_field,key,target|key==mapping && target==id }
      @records[id]
    end
  end
end
