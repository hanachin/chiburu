# frozen_string_literal: true
require_relative 'rbs_field_receiver_flow'
require_relative 'block_argument_flow'

module ChiburuPrototype
  # Trusted types and normal-path refinements only. Heap refinements die at
  # every call; a typed normal return followed by SETIV can establish one anew.
  class RbsClassFieldFlow
    Value = Struct.new(:owners, :nullable, keyword_init: true)
    Result = RbsFieldReceiverFlow::Result
    def initialize(snapshot, types:)
      @s=snapshot;@types=types;@receiver=ReceiverDispatchContext.new(snapshot)
      @cfg=CallableBodyClosure.new(snapshot);@operands=BlockArgumentFlow.new(snapshot)
      @ancestry=ConstructorReceiverFlow.new(snapshot)
    end
    def analyze(record:, self_context:, classref_sites:, runtime_bound:, world_epoch:)
      denied=->(why) { Result.new(send_sites:[],world_epoch:world_epoch,complete:false,fallback_reason:why) }
      return denied.call('class field source/frame/world gate denied') unless runtime_bound==true && @receiver.metadata_complete?
      return denied.call('class field self domain unsupported') unless self_context.is_a?(ReceiverDispatchContext::Bound) &&
        self_context.kind=='owner_ancestor' && self_context.anchor.start_with?('SingletonClass:')
      return denied.call('class field record unsupported') unless valid?(record)
      owner=self_context.anchor.delete_prefix('SingletonClass:')
      declarations=record['symbols'].grep(/^@/).to_h { |name| [name,value(@types.class_field_type(owner,name))] }
      rows=record['instructions'];by_pc=rows.each_with_index.to_h { |r,i|[r['pc'],i] };by_pc[record['ilen']]=rows.length
      states={0=>{regs:{},origins:{},fields:{}}};queue=[0];steps=0
      until queue.empty?
        index=queue.shift;next if index>=rows.length
        return denied.call('class field worklist budget') if (steps+=1)>10000
        input=states[index];out=input.transform_values(&:dup);row=rows[index];a,b,c=row['args'];op=row['op']
        case op
        when 'ENTER'
        when 'MOVE'
          out[:regs].delete(a);out[:origins].delete(a)
          out[:regs][a]=input[:regs][b] if input[:regs].key?(b)
          out[:origins][a]=input[:origins][b] if input[:origins].key?(b)
        when 'GETIV'
          field=record['symbols'][b];out[:regs].delete(a);out[:origins].delete(a)
          if (v=out[:fields][field] || declarations[field])
            out[:regs][a]=v;out[:origins][a]=field
          end
        when 'SETIV'
          field=record['symbols'][b];out[:fields].delete(field)
          out[:fields][field]=out[:regs][a] if declarations[field] && out[:regs][a]
          out[:origins].delete_if { |_slot,name|name==field }
        when 'SEND','SEND0','SSEND','SSEND0','SENDB','SSENDB'
          # Even a callback may mutate class ivars. No heap invariant is
          # strengthened merely because the method has an RBS declaration.
          out={regs:{},origins:{},fields:{}}
          site=classref_sites[row['pc']];fact=site && site['receiver_fact']
          if op=='SEND0' && fact.respond_to?(:exact_classrefs?) && fact.exact_classrefs?
            selector=record['symbols'][b]
            returns=fact.classrefs.map do |name|
              mapping=typed_lookup(name,selector)
              contract=@types.call_contract(mapping,positional_count:0,block_presence:'known_nil',keywords:'none')
              alternatives=contract.overloads.map { |mt|value(mt.type.return_type) }
              alternatives.reduce { |x,y|join_value(x,y) } if !alternatives.empty? && alternatives.all?
            end
            out[:regs][a]=returns.reduce { |x,y|join_value(x,y) } if !returns.empty? && returns.all?
          end
        when 'ARRAY','HASH'
          out[:regs].delete(a);out[:origins].delete(a)
        when 'BLOCK'
          # Capturing a frame does not execute its child. Reject possible
          # writes to this temporary separately before consuming the fact.
          out[:regs].delete(a);out[:origins].delete(a)
        else
          effect=OpcodeRegisterEffects.describe(record,row)
          if effect.local_normal?
            effect.writes.each { |slot|out[:regs].delete(slot);out[:origins].delete(slot) }
          else
            out={regs:{},origins:{},fields:{}}
          end
        end
        edges=@cfg.send(:successors,record,index,by_pc);return denied.call('class field CFG malformed') if edges[:error]
        edges[:indices].each do |dest|
          return denied.call('class field entry backedge') if dest==0
          next if dest>=rows.length
          branch=out.transform_values(&:dup)
          if %w[JMPIF JMPNOT JMPNIL].include?(op) && (v=out[:regs][a])
            target=by_pc[@cfg.send(:branch_target_pc,record,index,b)]
            truth=op=='JMPNIL' ? dest!=target : (op=='JMPIF' ? dest==target : dest!=target)
            # false and nil are different branches for JMPNIL. A nominal
            # ancestor may include FalseClass; never discard that path.
            false_chain=@receiver.send(:owner_closure,'FalseClass')
            false_possible=false_chain && v.owners.any? { |owner|false_chain.include?(owner) }
            refined=if truth
              owners=op=='JMPNIL' ? v.owners : v.owners.reject { |name|name=='FalseClass' }
              Value.new(owners:owners,nullable:false)
            else
              Value.new(owners:op!='JMPNIL' && false_possible ? ['FalseClass'] : [],nullable:v.nullable)
            end
            next if refined.owners.empty? && !refined.nullable
            branch[:regs][a]=refined
            branch[:fields][out[:origins][a]]=refined if out[:origins][a]
          end
          merged=states.key?(dest) ? merge(states[dest],branch) : branch
          if states[dest]!=merged
            states[dest]=merged;queue<<dest unless queue.include?(dest)
          end
        end
      end
      sites=rows.each_with_index.filter_map do |row,i|
        next unless %w[SEND SEND0 SENDB].include?(row['op'])
        a,b,c=row['args'];v=states.dig(i,:regs,a)
        next unless v
        anchors=v.owners+(v.nullable ? ['NilClass'] : [])
        bound=anchors.map { |name|@receiver.for_mapping("#{name}#_") }.reduce { |x,y|@receiver.union(x,y) }
        next unless bound
        {'site'=>{'irep'=>record['id'],'pc'=>row['pc'],'op'=>row['op']},
          'selector'=>record['symbols'][b],'receiver_fact'=>NativeCloneReceiverFlow::Fact.owner(bound),
          'static_receiver_send'=>row['op']=='SEND0' || c.between?(0,14),
          'argument_shape'=>row['op']=='SENDB' ? 'fixed_positional_with_block' : 'fixed_positional_no_block_or_keywords',
          'class_field_value'=>{'owners'=>v.owners,'nullable'=>v.nullable},
          'rbs_field_origin'=>{'self_owner'=>self_context.anchor,'sources'=>@types.sources},'effects_proven'=>false}
      end
      Result.new(send_sites:sites,world_epoch:world_epoch,complete:true)
    rescue StandardError, SystemStackError=>e
      denied.call("class field flow failed closed: #{e.class}")
    end
    private
    def typed_lookup(name,selector)
      return unless %w[methods core_methods method_native_aliases aot_lookup_methods].all? do |table|
        entries=@s.fetch(table,{})
        entries.is_a?(Hash) && entries.keys.all? do |mapping|
          mapping.is_a?(String) && mapping.include?('#') &&
            (mapping.split('#',2)[1]!=selector || @s['classes'].key?(mapping.split('#',2)[0]))
        end
      end
      chain=@ancestry.send(:constant_ancestors,"SingletonClass:#{name}")
      return unless chain
      chain.each do |owner|
        key="#{owner}##{selector}";row=@s['classes'][owner]
        return unless row && @s.fetch('method_visibility',{}).fetch(key,'public')=='public' &&
          %w[undefined_methods removed_native_methods native_methods].all? { |f|!row.fetch(f,[]).include?(selector) }
        return if @s.fetch('method_native_aliases',{}).key?(key) || @s.fetch('aot_lookup_methods',{}).key?(key)
        return @types.methods.key?(key) ? key : nil if %w[methods core_methods].any? { |f|@s.fetch(f,{}).key?(key) }
      end
      nil
    end
    def value(type)
      case type
      when RBS::Types::ClassInstance
        return unless type.name.namespace.absolute?
        name=type.name.to_s.delete_prefix('::')
        return Value.new(owners:[],nullable:true) if name=='NilClass'
        return unless @s['classes'].key?(name) && @s['classes'][name]['module']!=true
        nil_chain=@receiver.send(:owner_closure,'NilClass')
        Value.new(owners:[name],nullable:nil_chain && nil_chain.include?(name) || false)
      when RBS::Types::Optional
        v=value(type.type);v && Value.new(owners:v.owners,nullable:true)
      when RBS::Types::Bases::Nil then Value.new(owners:[],nullable:true)
      when RBS::Types::Union
        values=type.types.map { |t|value(t) };values.reduce { |x,y|join_value(x,y) } if values.all? && !values.empty?
      end
    end
    def join_value(x,y)
      return unless x && y
      names=(x.owners+y.owners).uniq.sort
      Value.new(owners:names,nullable:x.nullable || y.nullable) if names.length<=16
    end
    def merge(x,y)
      {regs:x[:regs].keys.intersection(y[:regs].keys).to_h { |k|[k,join_value(x[:regs][k],y[:regs][k])] }.compact,
        origins:x[:origins].select { |k,v|y[:origins][k]==v },
        fields:x[:fields].keys.intersection(y[:fields].keys).to_h { |k|[k,join_value(x[:fields][k],y[:fields][k])] }.compact}
    end
    def valid?(r)
      r && r['catch_handlers']==[] && @cfg.analyze_record(r).complete? &&
        @operands.send(:validate_frame,r)[:valid] && @operands.send(:entry_shape,r)[:valid] &&
        @operands.send(:validate_operand_tables,r,reject_unmodeled_control_flow:true).nil? &&
        r['instructions'].none? { |i|i.key?('core_fixed') || i.key?('core_operation') }
    end
  end
end
