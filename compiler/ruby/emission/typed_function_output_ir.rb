# frozen_string_literal: true
require_relative '../chiburu/lib/module_ir_wat_writer'
require_relative 'frame_definition_origin_ir'
module ChiburuPrototype
 module TypedFunctionOutputIR
  FRAME_ORIGIN=FrameDefinitionOriginIR
  def self.canonical_frame?(field)
   field.instance_of?(ModuleIR::AssemblyField) && field.style==:frame &&
    FRAME_ORIGIN.built_from?(field.value,field.definition,id:field.options.fetch(:id))
  end
  # The frame has already been lowered and structurally checked. Serialize
  # that exact Function, rather than walking the folded frame a second time.
  class Writer < ModuleIR::WatWriter
   def initialize
    @mnemonics={}
   end
   def supported?(function)
    return false unless function.instance_of?(ModuleIR::Function) && !function.import
    valid=true
    function.each_instruction do |i|
     valid=false if i.op==:call_indirect || i.op==:data_address
     i.arguments.each do |a|
      valid=false if a.is_a?(ModuleIR::Ref) && a.kind==:memory && a.id!='linear_memory'
     end
    end
    valid
   end
   def write(function)
    return nil unless supported?(function)
    out="(func $#{function.id}"
    [['param',function.params],['result',function.results],['local',function.locals]].each do |kind,types|
     out << " (#{kind} #{types.join(' ')})" unless types.empty?
    end
    out << "\n"
    pending=function.body.reverse
    until pending.empty?
     item=pending.pop
     if item.is_a?(String)
      out << item
      next
     end
     op=item.op
     if ModuleIR::Instruction::CONTROL.include?(op)
      out << op.to_s
      out << " (result #{item.results.join(' ')})" unless item.results.empty?
      out << "\n"
      pending << "end\n"
      (item.bodies.length-1).downto(0) do |index|
       pending.concat(item.bodies[index].reverse)
       pending << "else\n" if index>0
      end
      next
     end
     if ModuleIR::Instruction::FLOAT_BITS.include?(op)
      width=op==:f32_bits ? 32 : 64
      out << "f#{width}.const " << float_literal(item.arguments.fetch(0),width)
     else
      mnemonic=(@mnemonics[op] ||= (%i[br_if br_table].include?(op) ? op.to_s : op.to_s.sub('_','.')).freeze)
      out << mnemonic
      if ModuleIR::Instruction::MEMORY.key?(op)
       _,offset,alignment=item.arguments
       out << " offset=#{offset} align=#{alignment}"
      elsif !ModuleIR::Instruction::BULK_MEMORY.include?(op) && op!=:memory_size && op!=:memory_grow
       item.arguments.each do |arg|
        out << ' ' << (arg.is_a?(ModuleIR::Ref) ? '$'+arg.id : arg.to_s)
       end
      end
     end
     out << "\n"
    end
    out << ')'
   end
  end
 end
end
