# frozen_string_literal: true
module ChiburuWIT
  # vm_native_send returns from each/to_a/entries before the step arm. Its
  # only entry to vm_native_array_enum_next is dominated by the four-selector
  # check. Continuation insertion preserves that check. This source review
  # concerns consumer entry, not the descriptor's method/receiver/arguments.
  module NativeEnumeratorSteps
    SELECTORS=%w[next next_values peek peek_values].freeze
    HELPER='__array_enum_step'.freeze
    SOURCES={
      'native_ir/folded/native_value_runtime.json'=>'8cfd61c7af03f7a98575176d1cbf3e3c7c976db0123f3684276c7f0412e80516',
      'native_value_templates_ir.rb'=>'a6b7745583e6e3c4a973159d65805f33fbb3da6c82d4106df47c187dd42aac22',
      'enumerator_continuation_runtime_ir.rb'=>'c86eb65b7da21d25bba91355ea693f3353c88cc115777da9a9361ddf0e763816'
    }.freeze
    module_function
    def validate!
      raise ArgumentError,'native Enumerator step guard changed' unless SOURCES.all? do |name,sha|
        Digest::SHA256.file(File.expand_path('../chiburu/lib/'+name,__dir__)).hexdigest==sha
      end
      true
    end
    def callbacks(selector, names)
      ChiburuPrototype::GenericReachability::ENUM_DISPATCH.include?(selector) && !SELECTORS.include?(selector) ? names-[HELPER] : names
    end
    def summary(selectors)
      {'version'=>'native-enumerator-consumer-step-v1','step_selectors'=>(SELECTORS & selectors.to_a).sort,
       'source_sha256'=>SOURCES,'scope'=>'all reached selectors and literal producer targets; unknown dispatch rejected'}
    end
    def inactive_native_selectors!(selectors, finite)
      return [] if selectors.include?(HELPER) || !(SELECTORS & selectors.to_a).empty?
      rows=finite.select{|r|r.fetch('selector_superset_names').include?(HELPER)}
      raise ArgumentError,'unreviewed native Enumerator step edge' unless rows.size<=1 && rows.all? do |row|
        row.values_at('owner','callee','selector_superset_names')==['$vm_native_array_enum_next','$vm_send',[HELPER]]
      end
      [HELPER]
    end
  end
end
