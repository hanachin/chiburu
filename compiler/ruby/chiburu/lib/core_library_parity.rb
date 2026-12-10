# frozen_string_literal: true
module ChiburuPrototype
  # install_core has already assigned stable app-relative IREP IDs. Standard
  # definitions are isolated from user overrides until the VM is selected.
  module CoreLibraryParity
    def install_core_library!
      super
      @array_enum_step_targets ||= {}
      @snapshot['native_enum_step_definitions'] ||= {}
      @snapshot.fetch('core_methods',{}).each do |name,id|
        next if @snapshot['methods'].key?(name)
        @core_array_equal_irep=id if name=='Array#=='
        if name.start_with?('Array#','String#')
          selector=name.split('#',2).last
          @array_enum_step_targets[selector]=id
          @snapshot['native_enum_step_definitions'][name]=id if NativeValues::ENUM_STEP_METHODS.include?(selector)
        end
        @snapshot['methods'][name]=id
      end
    end
  end
  GenericGenerator.prepend(CoreLibraryParity)
end
