# frozen_string_literal: true
require 'json'
require_relative 'module_ir'
require_relative 'module_ir_wat_writer'
module ChiburuPrototype
  module ModuleIR
    # Persistent semantic instruction trees. WAT syntax is only emitted by
    # Writer; neither binding nor lowering reads or parses WAT.
    module NativeFoldedRecipeIR
      class Template
        attr_reader :document
        def self.load(path) = new(JSON.parse(File.binread(path)))
        def initialize(document)
          raise Invalid, 'unsupported folded native recipe' unless document['schema']=='chiburu.native-folded-ir' && document['version']==1
          @document=ModuleIR.freeze_copy(document)
          freeze
        end
        def bind(constants: {}, sequences: {}, definitions: {})
          Binding.new(self,constants,sequences,definitions)
        end
      end
      class Binding
        attr_reader :template, :constants, :sequences, :definitions
        def initialize(template,constants,sequences,definitions)
          @template,@constants,@sequences,@definitions=template,constants,sequences,definitions
        end
        def value(value)
          return value unless value.is_a?(Hash) && value.key?('binding')
          key=value.fetch('binding')
          bound=constants.fetch(key) { constants.fetch(key.to_sym) { raise Invalid,"missing integer binding #{key}" } }
          raise Invalid,"noninteger binding #{key}" unless bound.instance_of?(Integer)
          bound
        end
        def nodes(nodes)
          nodes.flat_map do |node|
            if node.key?('splice')
              key=node.fetch('splice')
              bound=sequences.fetch(key) { sequences.fetch(key.to_sym) { raise Invalid,"missing node sequence #{key}" } }
              raise Invalid,"nonstructural sequence #{key}" unless bound.is_a?(Array) && bound.all? { |n| n.is_a?(Hash) && n.key?('op') }
              self.nodes(bound)
            else
              [node.merge('arguments'=>node.fetch('arguments',EMPTY_ARRAY).map { |a| value(a) },
                'children'=>self.nodes(node.fetch('children',EMPTY_ARRAY)),
                'bodies'=>node.fetch('bodies',EMPTY_ARRAY).map { |b| self.nodes(b) })]
            end
          end
        end
        def fields
          template.document.fetch('fields').flat_map do |field|
            if field.key?('splice')
              key=field.fetch('splice');bound=definitions.fetch(key) { definitions.fetch(key.to_sym) { raise Invalid,"missing definition sequence #{key}" } }
              raise Invalid,"nonstructural definitions #{key}" unless bound.is_a?(Array) && bound.all? { |f| f.is_a?(Hash) && %w[function global].include?(f['kind']) }
              bound
            else
              [field]
            end
          end
        end
        def functions
          fields.select { |f| f['kind']=='function' }.map { |f| function(f) }
        end
        def local_declarations(field)
          field.fetch('locals').flat_map do |entry|
            next [entry] unless entry.is_a?(Hash) && entry.key?('splice_local')
            key=entry.fetch('splice_local')
            bound=sequences.fetch(key) { sequences.fetch(key.to_sym) { raise Invalid,"missing local declarations #{key}" } }
            raise Invalid,"invalid local declarations #{key}" unless bound.is_a?(Array) && bound.all? { |pair| pair.is_a?(Array) && pair.size==2 && pair[0].is_a?(String) && %w[i32 i64 f32 f64].include?(pair[1].to_s) }
            bound
          end
        end
        def function(field)
          locals=local_declarations(field)
          names=(field.fetch('params')+locals).each_with_index.to_h { |pair,n| [pair[0],n] }
          Function.new(id:field.fetch('id'),params:field.fetch('params').map { |p| p[1].to_sym },
            results:field.fetch('results').map(&:to_sym),locals:locals.map { |p| p[1].to_sym },
            body:lower(field.fetch('body'),names,[],bind:true))
        end
        def lower(nodes,names,labels,bind:false,output:nil)
          output ||= []
          nodes.each do |n|
            if bind && n.key?('splice')
              key=n.fetch('splice')
              bound=sequences.fetch(key) { sequences.fetch(key.to_sym) { raise Invalid,"missing node sequence #{key}" } }
              raise Invalid,"nonstructural sequence #{key}" unless bound.is_a?(Array) && bound.all? { |node| node.is_a?(Hash) && node.key?('op') }
              lower(bound,names,labels,bind:true,output:output)
              next
            end
            op=n.fetch('op').to_sym;args=n.fetch('arguments',EMPTY_ARRAY)
            args=args.map { |argument| value(argument) } if bind
            label=args.first
            args=case op
            when :local_get,:local_set,:local_tee then args.map { |a| a.is_a?(Integer) ? a : names.fetch(a) }
            when :br,:br_if,:br_table then args.map { |a| a.is_a?(Integer) ? a : labels.index(a) || (raise Invalid,"unknown label #{a}") }
            when :block,:loop,:if then []
            when :call then [Ref.new(:function,args.fetch(0))]
            when :global_get,:global_set then [Ref.new(:global,args.fetch(0))]
            when *Instruction::MEMORY.keys then [Ref.new(:memory,'linear_memory'),*args]
            when :memory_copy then [Ref.new(:memory,'linear_memory'),Ref.new(:memory,'linear_memory')]
            when :memory_fill,:memory_size,:memory_grow then [Ref.new(:memory,'linear_memory')]
            else args
            end
            lower(n.fetch('children',EMPTY_ARRAY),names,labels,bind:bind,output:output)
            bodies=n.fetch('bodies',EMPTY_ARRAY).map { |b| lower(b,names,[label,*labels],bind:bind) }
            output << Instruction.new(op,arguments:args,bodies:bodies,results:n.fetch('results',EMPTY_ARRAY).map(&:to_sym))
          end
          output
        end
        def bound_fields
          fields.map do |field|
            case field.fetch('kind')
            when 'function'
              field.merge('locals'=>local_declarations(field),'body'=>nodes(field.fetch('body')))
            when 'global'
              field.merge('value'=>value(field.fetch('value')))
            else raise Invalid,"unknown native field #{field['kind']}"
            end
          end
        end
        def write_fields
          # Construct typed functions first so malformed instructions fail before emission.
          functions
          bound_fields.map { |field| Writer.field(field) }.join("\n")
        end
      end
      module Writer
        module_function
        # Presentation of a fully bound, structurally validated field.
        def field(f)
          case f.fetch('kind')
          when 'function'
            params=f.fetch('params').map { |n,t| "(param #{n && "$#{n} "}#{t})" }
            locals=f.fetch('locals').map { |n,t| "(local #{n && "$#{n} "}#{t})" }
            exports=f.fetch('exports',[]).map { |name| "(export #{JSON.generate(name)})" }
            result=f.fetch('results').empty? ? [] : ["(result #{f.fetch('results').join(' ')})"]
            "(func#{f.fetch('id').start_with?('__native_export_') ? '' : ' $'+f.fetch('id')} #{(exports+params+result+locals).join(' ')} #{sequence(f.fetch('body'))})"
          when 'global'
            type=f.fetch('type');mutable=f.fetch('mutable') ? "(mut #{type})" : type
            global=Global.new(id:f.fetch('id'),type:type.to_sym,mutable:f.fetch('mutable'),value:f.fetch('value'))
            exports=f.fetch('exports',[]).map { |name| "(export #{JSON.generate(name)})" }.join(' ')
            "(global #{global.id.start_with?('__native_export_') ? '' : '$'+global.id} #{exports} #{mutable} (#{type}.const #{global.value}))"
          else raise Invalid,"unknown native field #{f['kind']}"
          end
        end
        def sequence(nodes) = nodes.map { |n| node(n) }.join(' ')
        def node(n)
          op=n.fetch('op').to_sym;args=n.fetch('arguments',EMPTY_ARRAY)
          mnemonic=if %i[f32_bits f64_bits].include?(op)
            op==:f32_bits ? 'f32.const' : 'f64.const'
          elsif %i[br_if br_table call_indirect return_call].include?(op)
            op.to_s
          else
            op.to_s.sub('_','.')
          end
          operands=case op
          when :local_get,:local_set,:local_tee,:br,:br_if,:br_table then args.map { |a| a.is_a?(Integer) ? a.to_s : "$#{a}" }
          when :call,:global_get,:global_set then args.map { |a| "$#{a}" }
          when :block,:loop,:if then args.compact.map { |a| "$#{a}" }
          when *Instruction::MEMORY.keys
            offset,align=args;default=Instruction::MEMORY.fetch(op)[1]
            [offset.zero? ? nil : "offset=#{offset}",align==default ? nil : "align=#{align}"].compact
          when :f32_bits,:f64_bits then [WatWriter.new.send(:float_literal,args.fetch(0),op==:f32_bits ? 32 : 64)]
          else args.map(&:to_s)
          end
          parts=[mnemonic,*operands]
          results=n.fetch('results',EMPTY_ARRAY);parts << "(result #{results.join(' ')})" unless results.empty?
          parts.concat(n.fetch('children',EMPTY_ARRAY).map { |child| node(child) })
          n.fetch('bodies',EMPTY_ARRAY).each_with_index do |body,i|
            parts << (%i[block loop].include?(op) ? sequence(body) : "(#{i.zero? ? 'then' : 'else'} #{sequence(body)})")
          end
          "(#{parts.join(' ')})"
        end
      end
    end
  end
end
