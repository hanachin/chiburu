# frozen_string_literal: true
require 'digest'

module ChiburuPrototype
  module ModuleIR
    # Transport outside executable IR, like AssemblyEmission. Producers retain
    # their structural fields through composition; text is never decoded.
    class RuntimeSectionEmission < String
      def initialize(fields)
        unless fields.is_a?(Array) && fields.all? { |field| field.instance_of?(AssemblyField) }
          raise Invalid, 'runtime section requires structural assembly fields'
        end
        writer=AssemblyWatWriter.new
        text=AssemblyCatalog.without_capture { fields.map { |field| writer.write_field(field) }.join("\n") }
        super(text)
        @fields=fields.dup.freeze
        @digest=Digest::SHA256.hexdigest(self)
        freeze
      end
      def checked_fields
        raise Invalid, 'runtime section text changed after emission' unless Digest::SHA256.hexdigest(self)==@digest
        @fields
      end
      def +(other)
        return RuntimeFieldSection.new(checked_fields)+other if other.instance_of?(RuntimeFieldSection)
        fields=checked_fields
        if other.instance_of?(self.class)
          fields=fields+other.checked_fields
        elsif !other.is_a?(String) || !/\A\s*\z/.match?(other)
          raise Invalid, 'runtime sections accept only typed sections or whitespace'
        end
        text=super(other)
        self.class.send(:composed,text,fields)
      end
      def self.join(parts,separator: "\n")
        parts.reduce(new([])) { |section,part| section+separator+part }
      end
      def self.composed(text,fields)
        section=allocate
        String.instance_method(:initialize).bind_call(section,text)
        section.instance_variable_set(:@fields,fields.freeze)
        section.instance_variable_set(:@digest,Digest::SHA256.hexdigest(section))
        section.freeze
      end
      private_class_method :composed
    end
  end
end
