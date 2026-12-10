# frozen_string_literal: true
module ChiburuPrototype
  module ModuleIR
    # Owned structural fields. Serialization is explicit at the output boundary.
    class RuntimeFieldSection
      def initialize(fields)
        raise Invalid,'runtime section requires structural assembly fields' unless fields.is_a?(Array) && fields.all? { |f| f.instance_of?(AssemblyField) }
        @fields=fields.dup.freeze
        freeze
      end
      def checked_fields = @fields
      def empty? = @fields.empty?
      def +(other)
        fields=if other.instance_of?(self.class) || other.instance_of?(RuntimeSectionEmission)
          other.checked_fields
        elsif other.is_a?(String) && /\A\s*\z/.match?(other)
          []
        else
          raise Invalid,'runtime sections accept only typed sections or whitespace'
        end
        self.class.new(@fields+fields)
      end
      def self.join(parts,separator: "\n")
        parts.reduce(new([])) { |section,part| section+separator+part }
      end
      def to_s
        AssemblyCatalog.without_capture do
          writer=AssemblyWatWriter.new
          @fields.map { |field| writer.write_field(field) }.join("\n")
        end
      end
      # Ruby string APIs request this explicit coercion for legacy callers.
      # A capture still rejects any plain String that loses the owned fields.
      def to_str = to_s
      def bytesize
        AssemblyCatalog.without_capture { writer=AssemblyWatWriter.new
          @fields.sum { |field| writer.write_field(field).bytesize }+[@fields.length-1,0].max }
      end
    end
  end
end
