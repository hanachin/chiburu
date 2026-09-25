# frozen_string_literal: true
module Chiburu
  # Limits specialize a VM for its application; they do not select Ruby semantics.
  module VMConfig
    LIMITS = {
      arena_bytes: ['CHIBURU_ARENA_BYTES', 8192, 65536],
      memory_max_bytes: ['CHIBURU_MEMORY_MAX_BYTES', 33_554_432, 4_294_901_760],
      max_program: ['CHIBURU_MAX_PROGRAM', nil, 16_777_216],
      max_strings: ['CHIBURU_MAX_STRINGS', 4_194_304, 268_435_455],
      max_floats: ['CHIBURU_MAX_FLOATS', 32, 1000],
      max_arrays: ['CHIBURU_MAX_ARRAYS', 1024, 1024],
      array_elems: ['CHIBURU_ARRAY_ELEMS', 4_194_304, 268_435_455],
      max_hashes: ['CHIBURU_MAX_HASHES', 1024, 1024],
      max_ivars: ['CHIBURU_MAX_IVARS', 128, 1024],
      max_objects: ['CHIBURU_MAX_OBJECTS', 32, 63],
      max_frames: ['CHIBURU_MAX_FRAMES', 16, 128],
      max_times: ['CHIBURU_MAX_TIMES', 256, 65536],
      max_enum_contexts: ['CHIBURU_MAX_ENUM_CONTEXTS', 8, 32],
      max_envs: ['CHIBURU_MAX_ENVS', 16, 4096],
      hash_elems: ['CHIBURU_HASH_ELEMS', 4_194_304, 268_435_455],
      max_classes: ['CHIBURU_MAX_CLASSES', 16, 16_383],
      max_ireps: ['CHIBURU_MAX_IREPS', nil, 4_294_967_290],
      max_regs: ['CHIBURU_MAX_REGS', 32, 255],
      stack_bytes: ['CHIBURU_STACK_BYTES', 131072, 16777216]
    }.freeze
    PROFILES = {'default' => {}, 'cli' => {memory_max_bytes: 0, array_elems: 268_435_455, hash_elems: 268_435_455, max_strings: 268_435_455}, 'mruby-test' => {max_arrays: 256, array_elems: 2048, max_ireps: 128, max_regs: 65, stack_bytes: 131072}, 'mruby-hash-test' => {max_arrays: 1024, array_elems: 8192, max_hashes: 128, max_ivars: 1024, max_objects: 63, max_frames: 32, max_envs: 512, hash_elems: 4096, max_ireps: 251, max_regs: 65, stack_bytes: 2097152}}.tap { |profiles|
      profiles['mruby-numeric-test'] = profiles.fetch('mruby-hash-test').merge(max_times: 4096, max_floats: 512, max_strings: 2048, arena_bytes: 32768)
    }.freeze

    def self.settings
      profile = ENV.fetch('CHIBURU_VM_PROFILE', 'default')
      preset = PROFILES.fetch(profile) { raise ArgumentError, "Unknown VM profile: #{profile}" }
      LIMITS.to_h do |key, (variable, default, maximum)|
        value = ENV.fetch(variable) { preset.fetch(key, default) }
        next [key, nil] if value.nil?
        text = value.to_s
        next [key, 0] if key == :memory_max_bytes && text == '0'
        raise ArgumentError, "#{variable} must be 1..#{maximum}" unless /\A[0-9]+\z/.match?(text) && (1..maximum).cover?(text.to_i)
        [key, text.to_i]
      end
    end

    def self.apply!
      raise ArgumentError, 'CHIBURU_MEMORY_GROW must be 0 or 1' unless %w[0 1].include?(ENV.fetch('CHIBURU_MEMORY_GROW', '1'))
      settings.each { |key, value| ENV[LIMITS.fetch(key).first] = value&.to_s }
    end
  end
end
