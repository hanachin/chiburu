# frozen_string_literal: true
require_relative 'module_assembly_ir'

module ChiburuPrototype
  module ModuleIR
    # Fold only authored expression trees, never adjacent stack instructions.
    # The only reductions are both-literal i32 add/mul modulo 2**32.
    class I32ConstantFold
      attr_reader :counts
      def initialize
        @counts={'i32_add'=>0,'i32_mul'=>0}
      end
      def assembly(source)
        raise Invalid,'module assembly required' unless source.instance_of?(Assembly)
        fields=source.fields.map { |item| field(item) }
        fields.each_with_index.all? { |item,index| item.equal?(source.fields[index]) } ? source : Assembly.new(fields)
      end
      def field(source)
        raise Invalid,'assembly field required' unless source.instance_of?(AssemblyField)
        value=case source.style
        when :native then native(source.value)
        when :frame then frame(source.value)
        when :shared,:leaf then flow(source.value)
        when :import,:memory,:global,:data,:type,:table,:dispatch,:dispatch_unknown then source.value
        else raise Invalid,"i32 folding does not support #{source.style}"
        end
        value.equal?(source.value) ? source : AssemblyField.new(source.style,value,**source.options)
      end
      def node(source)
        raise Invalid,'IREP tree node required' unless source.instance_of?(IREPFlow::Node)
        children=map_array(source.children) { |child| node(child) }
        bodies=map_array(source.bodies) { |body| map_array(body) { |child| node(child) } }
        if foldable?(source.op,children) { |child| child.op==:i32_const && child.arguments.length==1 && child.arguments.first.instance_of?(Integer) && child.children.empty? && child.bodies.empty? && child.results.empty? }
          return IREPFlow::Node.new(op: :i32_const,arguments:[reduce(source.op,*children.map { |child| child.arguments.first })],children:[],bodies:[],results:[])
        end
        return source if children.equal?(source.children) && bodies.equal?(source.bodies)
        IREPFlow::Node.new(op:source.op,arguments:source.arguments,children:children,bodies:bodies,results:source.results)
      end
      def expression(source)
        raise Invalid,'IREP value expression required' unless source.instance_of?(IREPValue::Expression)
        children=map_array(source.children) { |child| expression(child) }
        instruction=source.operation
        if foldable?(instruction.op,children) { |child| child.operation.op==:i32_const && child.operation.arguments.length==1 && child.operation.arguments.first.instance_of?(Integer) && child.children.empty? }
          return IREPValue::Expression.new(:i32_const,[reduce(instruction.op,*children.map { |child| child.operation.arguments.first })],[],instruction.origin)
        end
        children.equal?(source.children) ? source : IREPValue::Expression.new(instruction.op,instruction.arguments,children,instruction.origin)
      end
      def frame(source)
        raise Invalid,'structured IREP frame required' unless source.instance_of?(IREPFrame) && source.body
        replace(source,entry:sequence(source.entry),guard:sequence(source.guard),event:sequence(source.event),body:body(source.body))
      end
      private
      def foldable?(op,children)
        %i[i32_add i32_mul].include?(op) && children.length==2 && children.all? { |child| yield child }
      end
      def reduce(op,left,right)
        @counts.fetch(op.to_s)
        @counts[op.to_s]+=1
        value=(op==:i32_add ? left+right : left*right)&0xffff_ffff
        value>=0x8000_0000 ? value-0x1_0000_0000 : value
      end
      def map_array(source)
        result=source.map { |item| yield item }
        result.each_with_index.all? { |item,index| item.equal?(source[index]) } ? source : result.freeze
      end
      def sequence(nodes) = map_array(nodes) { |item| node(item) }
      # These are schema-preserving persistent copies of already validated IR.
      # Only expression roots change; bytecode/control/operand metadata stays shared.
      def replace(source,**attributes)
        return source if attributes.all? { |name,value| source.public_send(name).equal?(value) }
        result=source.dup
        attributes.each { |name,value| result.instance_variable_set(:"@#{name}",value) }
        result.freeze
      end
      def flow(source) = replace(source,nodes:sequence(source.nodes))
      def operation(source)
        return flow(source) if source.is_a?(IREPFlow)
        raise Invalid,'unsupported IREP operation' unless source.instance_of?(IREPValue)
        original=source.expression
        return source unless original
        folded=expression(original)
        folded.equal?(original) ? source : source.with_expression(folded)
      end
      def body(source)
        operations=map_array(source.operations) { |item| operation(item) }
        sites=source.sites.to_h { |index,site| [index,flow(site)] }
        sites=source.sites if sites.all? { |index,site| site.equal?(source.sites[index]) }
        replace(source,operations:operations,sites:sites.freeze)
      end
      def native(source)
        case source
        when Array then map_array(source) { |item| native(item) }
        when Hash
          result=source.to_h { |key,value| [key,native(value)] }
          children=result.fetch('children',[])
          if foldable?(result['op']&.to_sym,children) { |child| child['op']=='i32_const' && child.fetch('arguments',[]).length==1 && child['arguments'].first.instance_of?(Integer) && child.fetch('children',[]).empty? && child.fetch('bodies',[]).empty? && child.fetch('results',[]).empty? }
            return {'op'=>'i32_const','arguments'=>[reduce(result['op'].to_sym,*children.map { |child| child['arguments'].first })],
              'children'=>[],'bodies'=>[],'results'=>[]}.freeze
          end
          result.all? { |key,value| value.equal?(source[key]) } ? source : result.freeze
        else source
        end
      end
    end
  end
end
