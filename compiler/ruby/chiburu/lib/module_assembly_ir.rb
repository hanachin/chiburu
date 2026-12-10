# frozen_string_literal: true
require 'json'
require_relative 'emission_ir'
require_relative 'native_folded_recipe_ir'
require_relative 'shared_frame_ir'
require_relative 'irep_frame_ir'
require_relative 'direct_dispatch_wat_writer'
require_relative 'vm_module_assembly_ir'
require_relative 'irep_leaf_ir'
require_relative 'runtime_section_emission'
require_relative 'runtime_field_section'

module ChiburuPrototype
  module ModuleIR
    # Module ordering and declarations are semantic objects. The text catalog
    # below is an external compatibility bridge, never an executable IR node.
    class AssemblyField
      attr_reader :style, :value, :options, :definition
      def initialize(style, value, definition: nil, **options)
        valid=case style
        when :native then value.is_a?(Hash) && %w[function global].include?(value['kind'])
        when :interpreter then value.instance_of?(VMAssemblyFunction)
        when :leaf then value.instance_of?(IREPLeaf)
        when :shared then value.is_a?(SharedFrame)
        when :frame then value.instance_of?(IREPFrame) && value.body
        when :dispatch then value.instance_of?(DirectDispatch)
        when :import then value.instance_of?(Function) && value.import
        when :type then value.instance_of?(FunctionType)
        when :table then value.instance_of?(Table)
        when :dispatch_unknown then value.instance_of?(DirectDispatch) && value.table && value.holes.positive?
        when :memory then value.instance_of?(Memory)
        when :global then value.instance_of?(Global)
        when :data then value.instance_of?(Data)
        else false
        end
        raise Invalid,'assembly field requires structural IR' unless valid
        @style=style
        @value=value.is_a?(Hash) ? ModuleIR.freeze_copy(value) : value
        @options=ModuleIR.freeze_copy(options)
        @definition=definition || build_definition
        freeze
      end
      def build_definition
        case style
        when :native
          binding=NativeFoldedRecipeIR::Template.new('schema'=>'chiburu.native-folded-ir','version'=>1,'fields'=>[value]).bind
          value['kind']=='function' ? binding.function(value) : Global.new(id:value.fetch('id'),type:value.fetch('type').to_sym,mutable:value.fetch('mutable'),value:value.fetch('value'))
        when :interpreter,:leaf then value.function
        when :shared then value.function
        when :frame then value.function(id:options.fetch(:id))
        when :dispatch then value.function(id:options.fetch(:id))
        when :dispatch_unknown then value.table_definitions.last
        else value
        end
      end
      def exports
        names=style==:native ? value.fetch('exports',[]) : options.fetch(:exports,[])
        item=definition
        names.to_h { |name| [name,Ref.new(item.kind,item.id)] }
      end
    end

    class Assembly
      attr_reader :fields, :definitions, :exports, :function_structures
      def initialize(fields)
        raise Invalid,'assembly accepts only structural fields' unless fields.is_a?(Array) && fields.all? { |field| field.instance_of?(AssemblyField) }
        @fields=fields.dup.freeze
        @definitions=fields.map(&:definition).freeze
        index={};@exports={}
        definitions.each do |item|
          key=[item.kind,item.id]
          raise Invalid,"duplicate module definition #{key}" if index.key?(key)
          index[key]=item
        end
        fields.each do |field|
          field.exports.each do |name,ref|
            raise Invalid,"duplicate module export #{name}" if @exports.key?(name)
            raise Invalid,"unresolved module export #{name}" unless index.key?([ref.kind,ref.id])
            @exports[name]=ref
          end
        end
        @function_structures = {}.compare_by_identity
        definitions.grep(Function).each do |function|
          structure = ModuleIR.function_structure(function)
          @function_structures[function] = structure
          structure.fetch(:references).each do |ref|
            raise Invalid,"unresolved #{ref.kind} #{ref.id} from #{function.id}" unless index.key?([ref.kind,ref.id])
          end
        end
        @function_structures.freeze
        raise Invalid,'assembly supports one static table' if definitions.grep(Table).length>1
        definitions.grep(Table).each do |table|
          table.elements.each do |ref|
            raise Invalid,"unresolved table element #{ref.id}" unless index.key?([ref.kind,ref.id])
          end
        end
        definitions.grep(Data).each do |segment|
          memory=index.fetch([:memory,segment.memory.id])
          raise Invalid,'data outside initial memory' if segment.address+segment.bytes.bytesize>memory.minimum*65536
        end
        @exports.freeze
        freeze
      end
      def cleanup_completion_data(addresses)
        raise Invalid,'nonnegative completion addresses required' unless addresses.all? { |address| address.is_a?(Integer) && address>=0 }
        candidates=addresses.uniq.to_h { |address| [address,true] }
        counts=Hash.new(0)
        definitions.each do |item|
          case item
          when Data then counts[item.address]+=1
          when Global then counts[item.value]+=1 if item.type==:i32 && item.value>=0
          when Function
            function_structures.fetch(item).fetch(:i32_constants).each { |value,count| counts[value] += count }
          end
        end
        removed=[]
        kept=fields.reject do |field|
          item=field.definition
          discard=item.is_a?(Data) && candidates[item.address] && counts[item.address]==1
          removed << item.address if discard
          discard
        end
        [self.class.new(kept),{'candidate_addresses'=>candidates.length,'removed_addresses'=>removed,
          'legacy_fallback'=>false,'backend'=>'module_ir_constant_index',
          'scope'=>'existing completion-data cleanup only; no method deletion'}]
      end

      def remove_empty_data
        # An active, in-bounds empty segment writes no bytes. Keep declarations
        # referenced by semantic data IDs; no memory image or address changes.
        referenced={}
        function_structures.each_value do |structure|
          structure.fetch(:references).each { |ref| referenced[ref.id]=true if ref.kind==:data }
        end
        exports.each_value { |ref| referenced[ref.id]=true if ref.kind==:data }
        removed=[]
        kept=fields.reject do |field|
          data=field.definition
          discard=data.instance_of?(Data) && data.bytes.empty? && !referenced[data.id]
          removed << data.id if discard
          discard
        end
        result=removed.empty? ? self : Assembly.new(kept)
        [result,{'backend'=>'module_ir_empty_data','removed_segments'=>removed.length,
          'initial_memory_unchanged'=>true,'instruction_bodies_unchanged'=>true,'referenced_data_retained'=>true}]
      end

      def summary
        {'backend'=>'ordered_module_ir','definitions'=>definitions.length,
         'functions'=>definitions.count { |d| d.is_a?(Function) && !d.import },
         'tables'=>definitions.count { |d| d.is_a?(Table) },
         'types'=>definitions.count { |d| d.is_a?(FunctionType) },
         'imports'=>definitions.count { |d| d.is_a?(Function) && d.import },
         'data_segments'=>definitions.count { |d| d.is_a?(Data) },
         'globals'=>definitions.count { |d| d.is_a?(Global) },
         'exports'=>exports.length,'opaque_executable_fields'=>0,
         'legacy_producer_bridge'=>true,'post_writer_text_passes_separate'=>true}
      end
    end

    class AssemblyWatWriter
      def write(assembly)
        raise Invalid,'module assembly IR required' unless assembly.instance_of?(Assembly)
        AssemblyCatalog.without_capture { "(module\n"+assembly.fields.map { |field| write_field(field) }.join("\n")+"\n)" }
      end
      def write_field(field)
        value=field.value
        case field.style
        when :native
          NativeFieldReuse.write(field)
        when :interpreter then value.write
        when :leaf then IREPLeafWatWriter.new.write(value)
        when :shared then SharedFrameWatWriter.new.write(value)
        when :frame then IREPFrameWatWriter.new.write(value,id:field.options.fetch(:id))
        when :dispatch then DirectDispatchWatWriter.new(value).function(id:field.options.fetch(:id))
        when :type
          "(type $#{value.id} (func (param #{value.params.join(' ')}) (result #{value.results.join(' ')})))"
        when :table
          limits=[value.minimum,value.maximum].compact.join(' ')
          slots=value.elements.map { |ref| "$#{ref.id}" }.join(' ')
          "(table $#{value.id} #{limits} funcref) (elem (i32.const 0) #{slots})"
        when :dispatch_unknown
          writer=DirectDispatchWatWriter.new(value)
          "(func $vm_aot_unknown (type $vm_aot_type) #{DirectDispatchWatWriter::PARAMETERS} (return #{writer.unknown_result}))"
        when :import then WatWriter.import_field(value)
        when :memory then WatWriter.memory_field(value,export_name:field.options.fetch(:exports).fetch(0))
        when :global
          exported=field.options.fetch(:exports,[]).map { |name| "(export #{JSON.generate(name)})" }.join(' ')
          type=value.mutable ? "(mut #{value.type})" : value.type.to_s
          name=field.options[:anonymous] ? '' : "$#{value.id}"
          "(global #{name} #{exported} #{type} (#{value.type}.const #{value.value}))"
        when :data
          bytes=EmissionIR.escape_bytes(value.bytes)
          "(data (i32.const #{value.address}) \"#{bytes}\")"
        else raise Invalid,'unsupported assembly field'
        end
      end
    end

    class AssemblyCatalog
      PURE_KEY=:chiburu_runtime_field_sections
      def self.section_class = Thread.current[PURE_KEY] ? RuntimeFieldSection : RuntimeSectionEmission
      def self.section(fields) = section_class.new(fields)
      def self.with_field_sections
        previous=Thread.current[PURE_KEY];Thread.current[PURE_KEY]=true
        yield
      ensure
        Thread.current[PURE_KEY]=previous
      end
      SECTION_KEY=:chiburu_runtime_section_capture
      def self.section_capture? = !!Thread.current[SECTION_KEY]
      def self.capture_section
        previous=Thread.current[SECTION_KEY];Thread.current[SECTION_KEY]=true
        result=yield
        raise Invalid,'runtime section lost structural fields' unless result.instance_of?(RuntimeSectionEmission) || result.instance_of?(RuntimeFieldSection)
        fields=result.checked_fields
        result.instance_of?(section_class) ? result : section(fields)
      ensure
        Thread.current[SECTION_KEY]=previous
      end
      def self.join_sections(parts,separator: "\n")
        section_capture? ? section_class.join(parts,separator:separator) : parts.join(separator)
      end
      KEY=:chiburu_module_assembly_catalog
      def self.current = Thread.current[KEY]
      def self.without_capture
        previous=Thread.current[KEY];section=Thread.current[SECTION_KEY];pure=Thread.current[PURE_KEY]
        Thread.current[KEY]=nil;Thread.current[SECTION_KEY]=nil;Thread.current[PURE_KEY]=nil
        yield
      ensure
        Thread.current[KEY]=previous;Thread.current[SECTION_KEY]=section;Thread.current[PURE_KEY]=pure
      end
      def initialize(owner:nil)
        @owner=owner
        @texts=Hash.new { |h,k| h[k]=[] };@short_texts=[]
        @globals=JSON.parse(File.binread(File.join(__dir__,'native_ir/module_global_bridge.json'))).reject { |row| %w[heap next_object_id].include?(row['id']) }.map do |row|
          global=Global.new(id:row['id'],type:row['type'].to_sym,mutable:row['mutable'],value:row['value'])
          # Match only this declared constant. No WAT body is parsed or retained.
          literal=Regexp.escape(row.fetch('literal')).gsub('\\ ','\\s*')
          [Regexp.new('\\G'+literal),AssemblyField.new(:global,global,exports:row['exports'],anonymous:row['id'].start_with?('__assembly_global_'))]
        end
      end
      def begin_generation
        # Native producer caches outlive one generate call. Their structural
        # definitions must have the same lifetime. AOT frames and dispatchers
        # are rebuilt for the current retained IREP set and must not survive.
        @texts.each_value { |rows| rows.reject! { |_,field| %i[frame dispatch leaf interpreter].include?(field.style) } }
        @short_texts.reject! { |_,field| %i[frame dispatch leaf interpreter].include?(field.style) }
      end
      def frame_function(id)
        return nil unless @owner && id.start_with?('vm_aot_')
        @owner.instance_variable_get(:@aot_function_irs)&.[](Integer(id.delete_prefix('vm_aot_')))
      end
      def register(text,field)
        text=text.strip
        return text if text.empty?
        bucket=text.bytesize<48 ? @short_texts : @texts[text.byteslice(0,48)]
        bucket << [text,field] unless bucket.any? { |literal,_| literal==text }
        text
      end
      def consume(text)
        result=[];offset=0
        while offset<text.bytesize
          skip=/\G(?:\s+|;;[^\n]*(?:\n|\z))/.match(text,offset)
          if skip
            offset=skip.end(0);next
          end
          candidates=@texts[text.byteslice(offset,48)]+@short_texts
          found=candidates.find { |literal,_| text.byteslice(offset,literal.bytesize)==literal }
          if found
            literal,field=found;result << field;offset+=literal.bytesize;next
          end
          global=@globals.filter_map { |pattern,field| match=pattern.match(text,offset);match && [match,field] }.first
          if global
            result << global[1];offset=global[0].end(0);next
          end
          raise Invalid,"module producer has no typed definition at byte #{offset}: #{text.byteslice(offset,120).inspect}"
        end
        result
      end
    end

    module NativeAssemblyCapture
      def write_fields
        catalog=AssemblyCatalog.current
        return super unless catalog || AssemblyCatalog.section_capture?
        fields=bound_fields.map { |record| NativeFieldReuse.field(record) }
        return AssemblyCatalog.section(fields) if AssemblyCatalog.section_capture?
        fields.map { |field| catalog.register(NativeFoldedRecipeIR::Writer.field(field.value),field) }.join("\n")
      end
    end
    NativeFoldedRecipeIR::Binding.prepend(NativeAssemblyCapture)

    module SharedAssemblyCapture
      def write(helper)
        return AssemblyCatalog.section([AssemblyField.new(:shared,helper)]) if AssemblyCatalog.section_capture?
        text=super
        catalog=AssemblyCatalog.current
        return text unless catalog
        field=AssemblyField.new(:shared,helper)
        catalog&.register(text,field)
        text
      end
    end
    SharedFrameWatWriter.prepend(SharedAssemblyCapture)

    module FrameAssemblyCapture
      def write(frame,id:,cases:nil)
        text=super
        catalog=AssemblyCatalog.current
        catalog.register(text,AssemblyField.new(:frame,frame,definition:catalog.frame_function(id),id:id)) if catalog && frame.body
        text
      end
    end
    IREPFrameWatWriter.prepend(FrameAssemblyCapture)

    module LeafAssemblyCapture
      def write(leaf)
        text=super
        AssemblyCatalog.current&.register(text,AssemblyField.new(:leaf,leaf))
        text
      end
    end
    IREPLeafWatWriter.prepend(LeafAssemblyCapture)

    module DispatchAssemblyCapture
      def function(id:'vm_exec')
        text=super
        AssemblyCatalog.current&.register(text,AssemblyField.new(:dispatch,@plan,id:id))
        text
      end
    end
    DirectDispatchWatWriter.prepend(DispatchAssemblyCapture)
  end
end

module ChiburuPrototype
  module ModuleIR
    module NativeFieldReuse
      KEY = :chiburu_native_field_reuse
      LIMIT = 1024
      module_function
      def entries
        Thread.current[KEY] ||= {}
      end
      def clear
        Thread.current[KEY] = nil
      end
      def field(record)
        unless ENV['CHIBURU_NATIVE_FIELD_REUSE'] == '1'
          clear
          return AssemblyField.new(:native, record)
        end
        key = [record.fetch('kind'), record.fetch('id')]
        previous = entries.delete(key)
        if previous && same_value?(record, previous[0].value)
          canonical = previous[0].value
          entries[[canonical.fetch('kind'), canonical.fetch('id')].freeze] = previous
          return previous[0]
        end
        result = AssemblyField.new(:native, record)
        key = [result.value.fetch('kind'), result.value.fetch('id')].freeze
        entries.shift while entries.size >= LIMIT
        entries[key] = [result, nil]
        result
      end
      # Compare the complete new record without constructing another deep copy.
      # Only ordinary metadata values can match a previously owned record.
      def same_value?(value, owned)
        return true if value.equal?(owned)
        return false unless value.class == owned.class
        case value
        when Hash
          return false unless value.instance_of?(Hash) && value.size == owned.size
          value.each_pair do |key, child|
            return false unless key.instance_of?(String) && owned.key?(key) && same_value?(child, owned.fetch(key))
          end
          true
        when Array
          return false unless value.instance_of?(Array) && value.size == owned.size
          i = 0
          while i < value.size
            return false unless same_value?(value[i], owned[i])
            i += 1
          end
          true
        when String then value.instance_of?(String) && value == owned
        when Integer, Symbol, NilClass, TrueClass, FalseClass then value == owned
        else false
        end
      end
      def write(field)
        entry = entries[[field.value.fetch('kind'), field.value.fetch('id')]]
        return NativeFoldedRecipeIR::Writer.field(field.value) unless entry && entry[0].equal?(field)
        entry[1] ||= NativeFoldedRecipeIR::Writer.field(field.value).freeze
      end
    end
  end
end
