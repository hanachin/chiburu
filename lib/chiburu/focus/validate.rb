# frozen_string_literal: true
require_relative '../irep_graph'
module FocusValidation
  def self.check(bytes,fields)
    rite=Chiburu::Rite.new(bytes)
    meta=fields.select{|k,*|k==0}.to_h{|k,i,f,v|[f,Integer(v)]}
    raise Chiburu::FocusBuild::Unsupported, 'focus takes no arguments' unless meta.fetch(3)==0
    record=rite.records.fetch(meta.fetch(0))
    ins=rite.instructions.select{|x|x[:pc]>=record[:code]&&x[:pc]<record[:code]+record[:ilen]}
    raise Chiburu::FocusBuild::Unsupported, 'focus body was replaced' unless ins.map{|i|i[:name]}==%w[ENTER RETNIL] && rite.slice(ins[0][:pc]+1,3)=="\0\0\0".b
    {boundary:'after focus returns nil',focus_body_id:Chiburu::IrepGraph.new(rite).occurrences.fetch(meta[0])}
  end
end
