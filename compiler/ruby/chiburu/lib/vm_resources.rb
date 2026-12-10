# frozen_string_literal: true
module ChiburuPrototype
  module VmResources
    # Frames and guest objects live for one request. Larger standard-library
    # workloads need more than the former 1 MiB arena, without preallocating it.
    MAX_PAGES=1024
    MAX_BYTES=MAX_PAGES*65536
    def generic_value_runtime_wat
      @native_heap_max_bytes=MAX_BYTES; super
    end
    def generate
      @emission_memory_max_pages=MAX_PAGES;wat=super
      # Memory limits are set on IR before module serialization.
      @manifest['vm_resources']={'arena_max_bytes'=>MAX_BYTES,'allocation'=>'grow on demand; request-local arena','garbage_collection'=>false}
      wat
    end
  end
  GenericGenerator.prepend(VmResources)
end
