# frozen_string_literal: true
require_relative 'module_assembly_ir'

module ChiburuPrototype
  module ModuleIR
    # Direct-call closure and finite-selector specialization over typed IR.
    # No executable WAT is read, tokenized, or reconstructed.
    class AssemblyPruner
      attr_reader :manifest
      def initialize(functions:)
        @functions=functions
      end
      def named?(function) = !function.import && !function.id.start_with?('__native_export_')
      def dependencies(function)
        structure=ModuleIR.function_structure(function)
        raise Invalid,'indirect calls are outside trim closure' if structure.fetch(:indirect_call)
        structure.fetch(:references).select { |ref| ref.kind==:function }.map(&:id)
      end
      def closure(assembly)
        raise Invalid,'tables are outside trim closure' if assembly.definitions.any? { |d| d.is_a?(Table) }
        functions=assembly.definitions.grep(Function)
        named=functions.select { |f| named?(f) }.to_h { |f| [f.id,f] }
        roots=[]
        assembly.fields.each do |field|
          f=field.definition
          next unless f.is_a?(Function)
          if f.import
            roots << f.id
          elsif named?(f)
            roots << f.id unless field.exports.empty?
          else
            roots.concat(dependencies(f))
          end
        end
        reached={};queue=roots.uniq;cursor=0
        while cursor < queue.length
          id=queue[cursor];cursor+=1;next if reached[id]
          reached[id]=true;queue.concat(dependencies(named[id])) if named[id]
        end
        removed=named.keys.reject { |id| reached[id] }
        fields=assembly.fields.reject { |f| f.definition.is_a?(Function) && removed.include?(f.definition.id) }
        report={'retained_functions'=>(named.keys-removed).map { |id| '$'+id },
          'removed_functions'=>removed.map { |id| '$'+id },'roots'=>roots.uniq.map { |id| '$'+id },
          'rule'=>'direct-call dependency closure from every exported/unnamed function and non-function field; imports retained'}
        [Assembly.new(fields),report]
      end
      def tree(node)
        {'op'=>node.op.to_s,'arguments'=>node.arguments.map { |arg| arg.is_a?(Ref) ? arg.id : arg },
          'children'=>node.children.map { |child| tree(child) },
          'bodies'=>node.bodies.map { |body| body.map { |child| tree(child) } },'results'=>node.results}
      end
      def flow_nodes(flow) = flow.nodes.map { |node| tree(node) }
      def source_nodes(field)
        v=field.value
        case field.style
        when :native then v['kind']=='function' ? v.fetch('body') : []
        when :shared,:leaf then flow_nodes(v)
        when :interpreter
          (v.frame.entry+v.frame.guard+v.frame.event+v.sites.flat_map(&:nodes)+v.call_origin.nodes+v.dispatch.nodes+v.dispatch.early_dispatch).map { |n| tree(n) }
        when :frame
          nodes=(v.entry+v.guard+v.event).map { |n| tree(n) }
          v.body.operations.each { |op| nodes.concat(flow_nodes(op)) if op.is_a?(IREPFlow) }
          v.body.sites.each_value { |site| nodes.concat(flow_nodes(site)) }
          nodes
        else []
        end
      end
      def visit(nodes,&block)
        nodes.each do |node|
          block.call(node)
          visit(node.fetch('children',[]),&block)
          node.fetch('bodies',[]).each { |body| visit(body,&block) }
        end
      end
      def call_index(field)
        @call_indexes ||= {}
        @call_indexes[field] ||= begin
          expected=Hash.new(0);escaped={};calls=Hash.new { |h,k| h[k]=[] }
          field.definition.each_instruction do |instruction|
            instruction.arguments.grep(Ref).each do |ref|
              next unless ref.kind==:function
              if %i[call return_call].include?(instruction.op)
                expected[ref.id]+=1
              else
                escaped[ref.id]=true
              end
            end
          end
          visit(source_nodes(field)) do |node|
            next unless %w[call return_call].include?(node['op'])
            selectors=node.fetch('children',[]).map { |child| child['op']=='i32_const' ? child.fetch('arguments').first : nil }
            calls[node.fetch('arguments').first] << selectors
          end
          [expected,escaped,calls]
        end
      end
      def literals(assembly,target,argument:0)
        target=target.delete_prefix('$');values=[];unknown=false
        assembly.fields.each do |field|
          f=field.definition;next unless f.is_a?(Function)
          unknown=true if f.id==target && !field.exports.empty?
          expected,escaped,calls=call_index(field)
          selectors=calls[target].map { |args| args[argument] }
          values.concat(selectors.compact)
          unknown=true if escaped[target] || selectors.any?(&:nil?) || selectors.length!=expected[target]
        end
        [values.uniq.sort,unknown]
      end
      def value(node,selector,parameter)
        op=node.fetch('op');args=node.fetch('arguments',[])
        return selector&0xffffffff if op=='local_get' && args.map(&:to_s)==[parameter]
        return args.fetch(0)&0xffffffff if op=='i32_const'
        children=node.fetch('children',[]).map { |child| value(child,selector,parameter) }
        return nil if children.any?(&:nil?)
        a,b=children
        return nil if op=='i32_eqz' ? children.length!=1 : (op.start_with?('i32_') && children.length!=2)
        case op
        when 'i32_eq' then a==b ? 1 : 0
        when 'i32_ne' then a!=b ? 1 : 0
        when 'i32_eqz' then a==0 ? 1 : 0
        when 'i32_and' then a&b
        when 'i32_or' then a|b
        when 'i32_lt_u' then a<b ? 1 : 0
        when 'i32_le_u' then a<=b ? 1 : 0
        when 'i32_gt_u' then a>b ? 1 : 0
        when 'i32_ge_u' then a>=b ? 1 : 0
        end
      end
      def rewrite(nodes,domain,parameter)
        nodes.flat_map do |node|
          children=node.fetch('children',[]);bodies=node.fetch('bodies',[])
          if node['op']=='if' && node.fetch('arguments',[]).empty? && node.fetch('results',[]).empty? && children.length==1
            results=domain.to_h { |selector| [selector,value(children.first,selector,parameter)] }
            yes=domain.select { |v| results[v].nil? || results[v]!=0 }
            no=domain.select { |v| results[v].nil? || results[v]==0 }
            next rewrite(bodies[1] || [],no,parameter) if yes.empty?
            next rewrite(bodies[0] || [],yes,parameter) if no.empty?
            out=[rewrite(bodies[0] || [],yes,parameter)]
            out << rewrite(bodies[1],no,parameter) if bodies[1]
            next [node.merge('children'=>rewrite(children,domain,parameter),'bodies'=>out)]
          elsif node['op']=='select' && children.length==3
            choices=domain.map { |v| value(children[2],v,parameter) }
            next rewrite([children[0]],domain,parameter) if choices.all? { |v| !v.nil? && v!=0 }
            next rewrite([children[1]],domain,parameter) if choices.all? { |v| v==0 }
          end
          [node.merge('children'=>rewrite(children,domain,parameter),'bodies'=>bodies.map { |body| rewrite(body,domain,parameter) })]
        end
      end
      def specialize(assembly,target,parameter,domain)
        target=target.delete_prefix('$');parameter=parameter.delete_prefix('$')
        fields=assembly.fields.map do |field|
          next field unless field.definition.is_a?(Function) && field.definition.id==target
          raise Invalid,'selector function must have folded structural IR' unless field.style==:native
          record=field.value
          body=rewrite(record.fetch('body'),domain,parameter)
          body==record.fetch('body') ? field : AssemblyField.new(:native,record.merge('body'=>body))
        end
        Assembly.new(fields)
      end
      def prune(assembly,native_domain:nil)
        assembly=specialize(assembly,'vm_send','name',native_domain) if native_domain
        removed=[];rounds=[]
        loop do
          before=assembly.fields
          assembly,first=closure(assembly);removed |= first['removed_functions']
          domains={}
          @functions.each do |function,names|
            values,unknown=literals(assembly,function)
            values=nil if unknown
            domains[function]=values&.map { |id| names.key(id)&.to_s || raise(Invalid,"unknown selector #{function}: #{id}") }
            assembly=specialize(assembly,function,'op',values) if values && !values.empty?
          end
          assembly,last=closure(assembly);removed |= last['removed_functions']
          stable=before==assembly.fields
          rounds << {'round'=>rounds.length+1,'shared_function_domains'=>domains,'removed_functions'=>removed.dup,'changed'=>!stable}
          next unless stable
          @manifest=last.merge('removed_functions'=>removed,'shared_function_domains'=>domains,
            'backend'=>'module_ir_pruning','fixed_point'=>{'converged'=>true,'rounds'=>rounds.length,'history'=>rounds})
          return assembly
        end
      end
    end
  end
end
