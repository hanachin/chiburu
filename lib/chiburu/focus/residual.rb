# frozen_string_literal: true
require_relative 'validate'
require_relative '../irep_id'
module FocusResidual
  CHILD_OPERAND={'LAMBDA'=>2,'BLOCK'=>2,'METHOD'=>2,'EXEC'=>2,'TDEF'=>3,'SDEF'=>3}.freeze
  def self.build(bytes,fields,irep_id_width: 8)
    sentinels=Chiburu::IrepId.sentinels(irep_id_width)
    FocusValidation.check(bytes,fields)
    rite=Chiburu::Rite.new(bytes);fields=fields.map{|k,i,f,v|[k,i,f,Integer(v)]}
    meta=fields.select{|k,*|k==0}.to_h{|k,i,f,v|[f,v]};cut=meta.fetch(1);top=rite.records[0]
    children={};parent={};walk=nil
    walk=lambda do |i|
      j=i+1;children[i]=[]
      rite.records[i][:rlen].times{children[i]<<j;parent[j]=i;j=walk.call(j)}
      j
    end
    raise Chiburu::FocusBuild::Unsupported, 'invalid tree' unless walk.call(0)==rite.records.size
    instructions=rite.instructions.select{|i|i[:pc]>=top[:code]+cut&&i[:pc]<top[:code]+top[:ilen]}
    raise Chiburu::FocusBuild::Unsupported, 'extended continuation operands unsupported' if instructions.any?{|i|i[:name].start_with?('EXT')}
    value_fields=fields.select{|k,i,f,v|k==15||k==17}
    proc_mask=(1<<irep_id_width)-1
    captured_procs=value_fields.filter_map{|k,i,f,v|next unless (v&7)==3;(v>>3)&proc_mask}
    kept=(fields.select{|k,i,f,v|k==1&&f==2&&v<sentinels.fetch(:host)}.map(&:last)+captured_procs).uniq
    instructions.each do |i|
      if (operand=CHILD_OPERAND[i[:name]])
        kept<<children[0].fetch(bytes.getbyte(i[:pc]+operand))
      end
      if i[:name].start_with?('JMP')
        width=Chiburu::LENGTHS[bytes.getbyte(i[:pc])]
        offset=rite.slice(i[:pc]+width-2,2).unpack1('s>')
        raise Chiburu::FocusBuild::Unsupported, 'jump crosses focus boundary' if i[:pc]+width+offset<top[:code]+cut
      end
    end
    kept.uniq!;kept.each{|i|children.fetch(i).each{|c|kept<<c unless kept.include?(c)}};kept.sort!
    raise Chiburu::FocusBuild::Unsupported, 'root method unsupported' if kept.include?(0)
    roots=kept.select{|i|!kept.include?(parent[i])};mapping=kept.each_with_index.to_h{|old,i|[old,i+1]}
    code=rite.slice(top[:code]+cut,top[:ilen]-cut).dup
    instructions.each do |i|
      next unless (operand=CHILD_OPERAND[i[:name]])
      child=children[0].fetch(bytes.getbyte(i[:pc]+operand));ordinal=roots.index(child)
      raise Chiburu::FocusBuild::Unsupported, 'invalid root child' unless ordinal&&ordinal<256
      code.setbyte(i[:pc]-top[:code]-cut+operand,ordinal)
    end
    catches=top[:clen].times.map do |i|
      row=rite.slice(top[:code]+top[:ilen]+13*i,13).unpack('CNNN')
      raise Chiburu::FocusBuild::Unsupported, 'catch crosses focus boundary' if row.drop(1).any?{|pc|pc<cut}
      [row[0],*row.drop(1).map{|pc|pc-cut}].pack('CNNN')
    end.join
    tables=rite.send(:tables,top);pool_start=top[:code]+top[:ilen]+13*top[:clen]
    symbol_start=tables[:symbol_positions].empty? ? top[:position]+top[:size]-2 : tables[:symbol_positions][0]-2
    old_pool=rite.slice(pool_start+2,symbol_start-pool_start-2)
    pool=old_pool.dup;relocated={};relocated_raw={};appended_strings=0
    append_program_string=lambda do |v|
      relocated_raw[v] ||= begin
        off=(v>>3)&0x0fff_ffff;len=(v>>31)&0x0fff_ffff
        pos=32+16+code.bytesize+catches.bytesize+2+pool.bytesize+3
        pool<<[0,len].pack('Cn')<<rite.slice(off,len)<<"\0"
        appended_strings+=1
        (pos<<3)|(len<<31)|(1<<59)|5|(v&((1<<61)|(1<<62)))
      end
    end
    strings=fields.select{|k,i,f,v|k==7&&f==0&&((v>>59)&1)==1}.sort_by{|x|x[1]}
    strings.each do |k,i,f,v|
      relocated[i]=append_program_string.call(v)
    end
    fields.each do |k,i,f,v|
      append_program_string.call(v) if (k==15||k==17)&&(v&7)==5&&(v&(1<<60))==0&&((v>>59)&1)==1
    end
    symbols=tables[:symbols].dup
    all=rite.records.flat_map{|r|rite.send(:tables,r)[:symbols]}.compact.uniq
    kept_symbols=kept.flat_map{|i|rite.send(:tables,rite.records[i])[:symbols]}.compact
    symbols.concat(all-symbols-kept_symbols)
    used=instructions.flat_map{|i|Chiburu::Rite::SYMBOL_OPERANDS.fetch(i[:name],[]).map{|n|bytes.getbyte(i[:pc]+n)}}
    records=kept.map{|i|r=rite.records[i];rite.slice(r[:position],r[:size])}.join
    # A captured Symbol may later name a native or Ruby method (e.g. &symbol).
    # Its name remains a feature dependency even if its LOADSYM ran before focus.
    captured_symbol_hashes=fields.filter_map do |k,i,f,v|
      next unless (k==6 || k==11 || k==15 || k==17 || ((k==4||k==12)&&f==2)) && (v&7)==6 && v!=6
      ((v>>3)-1)&0xffffffff
    end
    captured_symbol_names=all.select{|name|captured_symbol_hashes.include?(name.bytes.reduce(2166136261){|h,b|((h^b)*16777619)&0xffffffff})}
    make=lambda do |analysis|
      names=analysis ? tables[:symbols].each_with_index.map{|s,i|used.include?(i)||captured_symbol_names.include?(s) ? s : nil} : symbols
      names += captured_symbol_names-names if analysis
      pool_bytes=analysis ? old_pool : pool
      pool_count=tables[:pool].size+(analysis ? 0 : appended_strings)
      encoded=names.map{|s|s ? [s.bytesize].pack('n')+s+"\0" : [65535].pack('n')}.join
      data=[pool_count].pack('n')+pool_bytes+[names.size].pack('n')+encoded
      record=[16+code.bytesize+catches.bytesize+data.bytesize,rite.u16(top[:position]+4),top[:nregs],roots.size,top[:clen],code.bytesize].pack('NnnnnN')+code+catches+data
      section='IREP'+[12+record.bytesize+records.bytesize].pack('N')+'0400'+record+records
      out=bytes[0,20]+section+"END\0"+[8].pack('N');out[8,4]=[out.bytesize].pack('N');out
    end
    actual=make.call(false);projection=make.call(true)
    before=Chiburu::IrepGraph.new(rite);after=Chiburu::IrepGraph.new(Chiburu::Rite.new(actual))
    mapping.each{|a,b|raise Chiburu::FocusBuild::Unsupported, 'body identity changed' unless before.occurrences[a]==after.occurrences[b]}
    raise Chiburu::FocusBuild::Unsupported, 'nondefault internal scope' if fields.any?{|k,i,f,v|k==5&&i>=rite.records.size&&v!=0}
    raise Chiburu::FocusBuild::Unsupported, 'captured closure unsupported' if fields.any?{|k,i,f,v|k==1&&f==0&&v!=0}
    changed=fields.filter_map do |k,i,f,v|
      if k==5
        next unless i==0||mapping.key?(i)
        i=mapping.fetch(i,0)
      elsif k==1&&f==2
        v=mapping.fetch(v) if v<sentinels.fetch(:host)
      elsif k==7&&f==0
        v=relocated.fetch(i,v)
      elsif k==0&&f==0
        v=mapping.fetch(v)
      elsif k==0&&f==1
        v=0
      elsif k==15 || k==17
        if (v&7)==3
          payload=v>>3;old=payload&proc_mask
          raise Chiburu::FocusBuild::Unsupported,'captured closure body missing' unless mapping.key?(old)
          v=(((payload&~proc_mask)|mapping.fetch(old))<<3)|3
        elsif (v&7)==5 && (v&(1<<60))==0 && ((v>>59)&1)==1
          v=relocated_raw.fetch(v)
        end
      elsif k==11 || (k==12&&f==2)
        raise Chiburu::FocusBuild::Unsupported, 'captured array Proc relocation unsupported' if (v&7)==3
        if (v&7)==5 && (v&(1<<60))==0
          raise Chiburu::FocusBuild::Unsupported, 'captured array raw String relocation unsupported'
        end
      elsif k==6
        v=0 if i==meta.fetch(4) # focus returns nil, without entering a callee frame
        raise Chiburu::FocusBuild::Unsupported, 'live register Proc relocation unsupported' if (v&7)==3
      end
      [k,i,f,v]
    end
    {bytes:actual,projection:projection,fields:changed,mapping:mapping,retained_count:kept.size,original_count:rite.records.size,strings_relocated:appended_strings}
  end
end
