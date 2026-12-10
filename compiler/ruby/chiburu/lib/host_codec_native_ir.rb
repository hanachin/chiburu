# frozen_string_literal: true
require_relative 'native_folded_recipe_ir'
module ChiburuPrototype
  module HostCodecNativeIR
    DOCUMENT=ModuleIR.freeze_copy(JSON.parse(File.binread(File.join(__dir__,'native_ir/host_codec_entry.json'))))
    TEMPLATES=DOCUMENT.fetch('variants').transform_values{|doc|ModuleIR::NativeFoldedRecipeIR::Template.new(doc)}.freeze
    module_function
    def write(floor:,abi:)
      DOCUMENT.fetch('limits').each do |name,value|
        raise ModuleIR::Invalid,"Host codec limit changed: #{name}" unless HostCodecEntryContract.const_get(name)==value
      end
      bits=(abi.fetch('app_collection') ? 4 : 0)|(abi.fetch('vm_array') ? 2 : 0)|(abi.fetch('vm_hash') ? 1 : 0)
      TEMPLATES.fetch(bits.to_s).bind(constants:{heap_floor:floor}).write_fields
    end
  end
end
