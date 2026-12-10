# frozen_string_literal: true
require_relative 'rbs_keyword_yield_relation'
module ChiburuPrototype
  # Fresh literals plus immutable Symbol entry names. Unknown callbacks revoke
  # lookup stability; later literals cannot resurrect that premise.
  class FiniteInterpolationFlow
    STABLE=Object.new.freeze
    Value=Struct.new(:kind,:names)
    def initialize(snapshot,types:)
      @s=snapshot;@relation=RbsKeywordYieldRelation.new(snapshot,types:types)
      @cfg=CallableBodyClosure.new(snapshot)
    end
    def prove(record:,context:,runtime_bound:)
      return {} unless runtime_bound==true && @relation.valid?(record) &&
        context.is_a?(Hash) && context['present']==true &&
        context['names'].is_a?(MethodEntryNameFlow::SymbolNameSet) &&
        @relation.native?('Symbol','to_s') && string_to_s?
      names=context['names'].names
      return {} unless names.is_a?(Set) && names.size.between?(1,16) && names.all? { |n|n.is_a?(String) && n.valid_encoding? && !n.empty? }
      spec=ClosureValues::PositionalEntry.decode(record['instructions'][0]['args'][0])
      return {} unless spec[:required].positive? && spec.values_at(:optional,:rest,:post,:keywords,:keyword_rest,:no_block).all?(&:zero?)
      rows=record['instructions'];by_pc=rows.each_with_index.to_h { |r,i|[r['pc'],i] };by_pc[record['ilen']]=rows.length
      seed={STABLE=>true,1=>Value.new(:symbol,names.to_a.sort).freeze}
      states={0=>{}};queue=[0];steps=0
      while (i=queue.shift)
        return {} if (steps+=1)>4096
        out=transfer(record,rows[i],states[i],seed)
        edges=@cfg.send(:successors,record,i,by_pc);return {} if edges[:error]
        edges[:indices].each do |dest|
          return {} if dest==0
          merged=states.key?(dest) ? states[dest].select { |k,v|out[k]==v } : out.dup
          if states[dest]!=merged
            states[dest]=merged;queue<<dest unless queue.include?(dest)
          end
        end
      end
      rows.each_with_index.each_with_object({}) do |(row,i),result|
        next unless row['op']=='STRCAT' && states[i]
        value=transfer(record,row,states[i],seed)[row['args'][0]]
        result[i]=value.names if value&.kind==:string
      end
    rescue StandardError, SystemStackError
      {}
    end
    def transfer(record,row,input,seed)
      out=input.dup;a,b=row['args']
      case row['op']
      when 'ENTER' then out=seed.dup
      when 'MOVE' then out.delete(a);out[a]=input[b] if input.key?(b)
      when 'STRING'
        item=record.fetch('pool',[])[b]
        hex=item.is_a?(Hash) && item['type']==0 && item['bytes']
        text=hex.is_a?(String) && hex.match?(/\A(?:[0-9a-fA-F]{2})*\z/) && [hex].pack('H*').force_encoding(Encoding::UTF_8)
        out.delete(a);out[a]=Value.new(:string,[text]).freeze if text && text.valid_encoding? && text.bytesize<=512
      when 'STRCAT'
        left=input[a];right=input[a+1]
        return {} unless input[STABLE] && left.is_a?(Value) && left.kind==:string && right.is_a?(Value)
        names=left.names.product(right.names).map { |x,y|x+y }.uniq.sort
        return {} unless names.length.between?(1,16) && names.all? { |n|n.bytesize<=512 && n.valid_encoding? }
        out[a]=Value.new(:string,names).freeze
      when 'JMP','JMPIF','JMPNOT','JMPNIL','NOP'
      else
        effect=OpcodeRegisterEffects.describe(record,row)
        if effect.local_normal?
          effect.writes.each { |r|out.delete(r) }
        else
          out={}
        end
      end
      out
    end
    def string_to_s?
      semantics=@relation.instance_variable_get(:@semantics)
      owners=semantics.send(:owners,'String')
      return false unless @s.dig('classes','String','builtin')==true && owners && semantics.send(:clean?,owners,'to_s')
      rows=semantics.send(:rows,owners,'to_s')
      rows.all? do |table,mapping,id|
        next false unless %w[methods core_methods].include?(table) && mapping=='String#to_s' && @s['core_methods'][mapping]==id
        r=@s['ireps'].find { |row|row['id']==id }
        r && r['catch_handlers']==[] && r['children']==[] && r['instructions'].map { |i|i.values_at('op','args') }==[['ENTER',[0]],['RETSELF',[]]] &&
          r['instructions'].none? { |i|i.key?('core_operation') || i.key?('core_fixed') }
      end
    end
  end
end
