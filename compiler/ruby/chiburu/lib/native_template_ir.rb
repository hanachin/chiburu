# frozen_string_literal: true

require 'json'
require_relative 'module_ir'
require_relative 'module_ir_wat_writer'

module ChiburuPrototype
  module ModuleIR
    # Loads persistent, authored structural recipes and substitutes typed values
    # at the instruction level. This class deliberately has no WAT reader.
    module NativeTemplateIR
      VERSION = 1

      class Invalid < ModuleIR::Invalid; end

      class Template
        attr_reader :functions, :globals, :memories, :exports, :metadata, :definition_order

        def self.load(path)
          new(JSON.parse(File.read(path)))
        rescue JSON::ParserError => error
          raise Invalid, "invalid native IR recipe JSON: #{error.message}"
        end

        def initialize(document)
          raise Invalid, 'unsupported native template schema' unless document.is_a?(Hash) && document['schema'] == 'chiburu.native-template-ir' && document['version'] == VERSION
          @functions = Array(document['functions']).map { |entry| validate_function(entry) }.freeze
          raise Invalid, 'duplicate function IDs' unless @functions.map { |f| f.fetch('id') }.uniq.size == @functions.size
          @globals = Array(document['globals']).map { |entry| validate_global(entry) }.freeze
          @memories = Array(document['memories']).map { |entry| Memory.new(id: entry.fetch('id'), minimum: entry.fetch('minimum'), maximum: entry.fetch('maximum')) }.freeze
          @definition_order=Array(document['definition_order']).map { |item| ModuleIR.freeze_copy(item) }.freeze
          @exports = (document['exports'] || {}).to_h { |name, id| [name.to_s.freeze, id.to_s.freeze] }.freeze
          @metadata = @functions.to_h { |f| [f.fetch('id'), {'param_names'=>f.fetch('param_names', []), 'local_names'=>f.fetch('local_names', [])}.freeze] }.freeze
          known = @functions.map { |f| f.fetch('id') } + @globals.map { |g| g.fetch('id') } + @memories.map(&:id)
          raise Invalid, 'export references an absent function' unless @exports.values.all? { |id| known.include?(id) }
          freeze
        end

        def lower(constants: {}, sequences: {})
          @functions.map { |recipe| lower_function(recipe, constants, sequences) }.freeze
        end

        def function(id, constants: {}, sequences: {})
          recipe = @functions.find { |f| f.fetch('id') == id.to_s }
          raise Invalid, "unknown template function #{id}" unless recipe
          lower_function(recipe, constants, sequences)
        end

        def program(constants: {}, sequences: {})
          funcs = lower(constants: constants, sequences: sequences)
          globals = resolved_globals(constants)
          refs = funcs.to_h { |f| [f.id, Ref.new(:function, f.id)] }.merge(globals.to_h { |g| [g.id, Ref.new(:global, g.id)] }).merge(@memories.to_h { |m| [m.id, Ref.new(:memory, m.id)] })
          Program.new(definitions: ordered_definitions(funcs,globals), exports: @exports.to_h { |name, id| [name, refs.fetch(id)] })
        end

        def resolved_globals(constants)
          @globals.map do |g|
            value=g.fetch('value')
            if value.is_a?(Hash)
              key=value.fetch('binding')
              raise Invalid,"missing constant binding #{key}" unless constants.key?(key) || constants.key?(key.to_sym)
              value=constants.fetch(key) { constants.fetch(key.to_sym) }
              raise Invalid,"#{key} must be an exact integer" unless value.instance_of?(Integer)
            end
            Global.new(id:g.fetch('id'),type:g.fetch('type').to_sym,mutable:g.fetch('mutable'),value:value)
          end
        end

        # WAT is created only here, from validated typed IR. Replacing writer
        # allocation IDs with authored semantic IDs keeps assembly guards useful.
        def write(constants: {}, sequences: {})
          fields=write_fields(constants:constants,sequences:sequences)
          kind_by_id=@functions.to_h { |f| [f.fetch('id'),'func'] }.merge(@globals.to_h { |g| [g.fetch('id'),'global'] }).merge(@memories.to_h { |m| [m.id,'memory'] })
          exports=@exports.map do |name,id|
            raise Invalid,"unknown export target #{id}" unless kind_by_id.key?(id)
            escaped='"'+name.b.bytes.map { |byte| format('\\%02x',byte) }.join+'"'
            "(export #{escaped} (#{kind_by_id.fetch(id)} $#{id}))"
          end.join("\n")
          "(module\n#{fields}\n#{exports})\n"
        end

        # Emits only typed definition fields for insertion into an existing
        # final module assembler; no source WAT fragment is returned.
        def write_fields(constants: {}, sequences: {}, include_memories: true)
          funcs=lower(constants:constants,sequences:sequences)
          globals=resolved_globals(constants)
          definitions=ordered_definitions(funcs,globals)
          definitions=definitions.reject { |d| d.instance_of?(Memory) } unless include_memories
          writer=WatWriter.new
          writer.instance_variable_set(:@program,nil)
          names={};definitions.each_with_index { |d,n| names[[d.kind,d.id]]="$n#{n}" }
          definitions.grep(Function).each do |function|
            function.each_instruction { |instruction| instruction.arguments.grep(Ref).each { |ref| names[[ref.kind,ref.id]] ||= "$#{ref.id}" } }
          end
          writer.instance_variable_set(:@names,names)
          fields=definitions.map do |d|
            field=writer.send(:definition,d)
            d.instance_of?(Function) ? preserve_local_names(field,d,sequences) : field
          end.join("\n")
          definitions.each_with_index.reduce(fields) { |text,(d,n)| text.gsub(/\$n#{n}\b/,"$#{d.id}") }
        ensure
          writer&.instance_variable_set(:@program,nil)
          writer&.instance_variable_set(:@names,nil)
        end

        private

        def validate_function(entry)
          raise Invalid, 'function recipe must be an object' unless entry.is_a?(Hash)
          id = entry['id']
          raise Invalid, 'function ID must be a nonempty string' unless id.is_a?(String) && !id.empty?
          raise Invalid, "recipe for #{id} has unknown fields" unless (entry.keys - %w[id params results locals body origin param_names local_names]).empty?
          %w[params results locals body].each { |key| raise Invalid, "#{id}: #{key} must be an array" unless entry.fetch(key, []).is_a?(Array) }
          ModuleIR.freeze_copy(entry)
        end

        def validate_global(entry)
          raise Invalid, 'global recipe must be an object' unless entry.is_a?(Hash)
          id=entry.fetch('id');type=entry.fetch('type').to_sym;mutable=entry.fetch('mutable');value=entry.fetch('value')
          raise Invalid,'invalid global ID' unless id.is_a?(String) && !id.empty?
          raise Invalid,'invalid global type' unless %i[i32 i64].include?(type)
          raise Invalid,'invalid global mutability' unless [true,false].include?(mutable)
          if value.is_a?(Hash)
            raise Invalid,'invalid global binding marker' unless value.keys.sort==%w[binding type] && value['binding'].is_a?(String) && !value['binding'].empty? && value['type'].to_s=="#{type}_const"
          else
            Global.new(id:id,type:type,mutable:mutable,value:value)
          end
          ModuleIR.freeze_copy({'id'=>id,'type'=>type.to_s,'mutable'=>mutable,'value'=>value})
        rescue KeyError, NoMethodError => error
          raise Invalid, "invalid global recipe: #{error.message}"
        end

        def lower_function(recipe, constants, sequences)
          local_types,_=expanded_locals(recipe,sequences)
          Function.new(id: recipe.fetch('id'), params: recipe.fetch('params', []).map(&:to_sym),
            results: recipe.fetch('results', []).map(&:to_sym), locals: local_types,
            body: lower_body(recipe.fetch('body', []), constants, sequences), origin: recipe.fetch('origin', {}))
        end

        def expanded_locals(recipe,sequences)
          types=[];names=[]
          recipe.fetch('locals',[]).each do |local|
            if local.is_a?(Hash) && local.keys==['splice_local']
              key=local.fetch('splice_local');raise Invalid,"missing local type binding #{key}" unless sequences.key?(key) || sequences.key?(key.to_sym)
              values=sequences.fetch(key) { sequences.fetch(key.to_sym) }
              valid=values.is_a?(Array) && values.all? { |v| v.is_a?(String) || v.is_a?(Symbol) } && values.map(&:to_sym).all? { |v| TYPES.include?(v) }
              raise Invalid,"local type binding #{key} must be an array of value types" unless valid
              types.concat(values.map(&:to_sym));names.concat(Array.new(values.size))
            else
              types << local.to_sym;names << nil
            end
          end
          [types,names]
        end

        def remap_symbols(text, ir_program)
          allocation=ir_program.definitions.each_with_index.to_h { |d,n| ["$n#{n}","$#{d.id}"] }
          text.gsub(/\$n\d+\b/) { |name| allocation.fetch(name) { raise Invalid, "unknown writer symbol #{name}" } }
        end

        def ordered_definitions(funcs,globals)
          all={};funcs.each { |d| all[[:function,d.id]]=d };globals.each { |d| all[[:global,d.id]]=d };@memories.each { |d| all[[:memory,d.id]]=d }
          return funcs+globals+@memories if @definition_order.empty?
          ordered=@definition_order.map { |item| all.fetch([item.fetch('kind').to_sym,item.fetch('id')]) { raise Invalid,"unknown ordered definition #{item}" } }
          raise Invalid,'definition_order is incomplete or duplicated' unless ordered.size==all.size && ordered.uniq.size==all.size
          ordered
        end

        def preserve_local_names(field,function,sequences)
          meta=@metadata.fetch(function.id)
          params=meta.fetch('param_names'); locals=meta.fetch('local_names')
          _types,dynamic_names=expanded_locals(@functions.find { |f| f.fetch('id')==function.id },sequences)
          locals=Array.new(function.locals.size) { |n| locals[n] || dynamic_names[n] }
          names=params+locals
          return field if names.empty? || names.all?(&:nil?)
          field=field.dup
          if params.size==function.params.size && params.any?
            field.sub!("(param #{function.params.join(' ')})", "(param #{function.params.each_with_index.map { |t,n| [params[n] && "$#{params[n]}",t.to_s].compact.join(' ') }.join(' ')})")
          end
          if locals.size==function.locals.size && locals.any?
            field.sub!("(local #{function.locals.join(' ')})", "(local #{function.locals.each_with_index.map { |t,n| [locals[n] && "$#{locals[n]}",t.to_s].compact.join(' ') }.join(' ')})")
          end
          names.each_with_index do |name,index|
            next unless name
            field.gsub!(/\b(local\.(?:get|set|tee)) #{index}\b/, "\\1 $#{name}")
          end
          field
        end

        def lower_body(items, constants, sequences)
          raise Invalid, 'instruction sequence must be an array' unless items.is_a?(Array)
          items.flat_map do |item|
            if item.is_a?(Hash) && item.keys == ['splice']
              name = item.fetch('splice')
              raise Invalid, "missing sequence binding #{name}" unless sequences.key?(name) || sequences.key?(name.to_sym)
              sequence = sequences.fetch(name) { sequences.fetch(name.to_sym) }
              raise Invalid, "sequence binding #{name} must be typed instructions" unless sequence.is_a?(Array) && sequence.all? { |i| i.instance_of?(Instruction) }
              sequence
            else
              [lower_instruction(item, constants, sequences)]
            end
          end.freeze
        end

        def lower_instruction(record, constants, sequences)
          raise Invalid, 'instruction recipe must be an object' unless record.is_a?(Hash) && record['op'].is_a?(String)
          op = record.fetch('op').to_sym
          args = Array(record['arguments']).map do |arg|
            if arg.is_a?(Hash) && arg.keys.sort == %w[binding type]
              key = arg.fetch('binding')
              expected = arg.fetch('type').to_sym
              raise Invalid, "constant binding type must match #{op}" unless op == expected
              raise Invalid, "missing constant binding #{key}" unless constants.key?(key) || constants.key?(key.to_sym)
              value = constants.fetch(key) { constants.fetch(key.to_sym) }
              raise Invalid, "#{key} must be an exact integer" unless value.instance_of?(Integer)
              value
            elsif arg.is_a?(Hash) && arg.keys.sort == %w[id kind]
              Ref.new(arg.fetch('kind').to_sym, arg.fetch('id'))
            else
              arg
            end
          end
          bodies = Array(record['bodies']).map { |body| lower_body(body, constants, sequences) }
          Instruction.new(op, arguments: args, bodies: bodies,
            results: Array(record['results']).map(&:to_sym), origin: record.fetch('origin', {}))
        rescue KeyError, ArgumentError => error
          raise Invalid, "invalid instruction recipe: #{error.message}"
        end
      end
    end
  end
end
