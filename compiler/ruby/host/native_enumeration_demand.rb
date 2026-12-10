# frozen_string_literal: true
require_relative '../chiburu/lib/native_typed_enumerator_flow'

module ChiburuWIT
  # A selector union, not receiver/argument flow. The closed Rack proof excludes
  # external descriptors and definitions; every reached explicit producer must
  # contribute its literal target. Native constructors/copies use the existing
  # reviewed declaration. Final emitted native edges are checked independently.
  module NativeEnumerationDemand
    C=ChiburuPrototype
    module_function

    def validate!(snapshot)
      flow=C::NativeTypedEnumeratorFlow
      raise ArgumentError, 'unreviewed native Enumerator producers' unless
        flow.reviewed_declaration?(flow.declaration) &&
        Digest::SHA256.file(File.expand_path('../chiburu/lib/native_values.rb',__dir__)).hexdigest==flow::NATIVE_VALUES_SHA256
      raise ArgumentError, 'saved executable descriptor outside producer union' if
        snapshot.fetch('objects').any?{|o|%w[NativeProc Closure Enumerator Frame CallFrame Continuation Binding].include?(o['kind']) || o.key?('method_value')}
      raise ArgumentError, 'saved method closure outside producer union' unless snapshot.fetch('method_closures',{}).empty?
      true
    end

    def implicit_selectors
      C::NativeTypedEnumeratorFlow.implicit_selector_domain || raise(ArgumentError,'unknown implicit Enumerator producer')
    end

    def callbacks(selector, callbacks)
      # The descriptor target is rooted at construction, even if it escapes or
      # is never advanced. All non-target callbacks remain conservative.
      C::GenericReachability::ENUM_DISPATCH.include?(selector) ? callbacks-C::NativeValues::ENUM_METHODS : callbacks
    end

    def summary
      {'version'=>'wit-native-enumerator-producer-union-v1',
       'declaration_sha256'=>C::NativeTypedEnumeratorFlow::DECLARATION_SHA256,
       'implicit_selectors'=>implicit_selectors,
       'explicit_producers'=>'every reached finite literal to_enum/enum_for target retained',
       'saved_descriptors'=>'rejected', 'unknown_explicit_producer'=>'reject method closure',
       'consumer_receiver_or_arguments_narrowed'=>false}
    end
  end
end
