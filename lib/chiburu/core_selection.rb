# frozen_string_literal: true
require 'json'
require 'set'
require_relative 'method_aliases'

module Chiburu
  # Retain internal Ruby methods reachable from application symbols and opcodes.
  # Public aliases share roots; calls inside retained bodies extend the closure.
  class CoreSelection
    NAMES = [
      %w[each each_pair], %w[times], %w[map collect], %w[sum], %w[count], %w[find detect],
      %w[reduce inject], %w[loop], %w[uniq], %w[select find_all filter], %w[all?], %w[any?],
      %w[delete_if], %w[each_with_index], %w[sort], %w[sort_by], %w[compact], %w[to_a entries],
      %w[reject], %w[partition], %w[grep], %w[map! collect!], %w[each_index], %w[concat],
      %w[replace], %w[reverse], %w[reverse!], %w[sort!], %w[index find_index], %w[rindex],
      %w[delete], %w[each_byte], %w[each_line], %w[sub sub! gsub gsub!], %w[initialize new],
      ['[]'], %w[default], %w[delete], %w[fetch], %w[each_key], %w[each_value], %w[map collect],
      [], %w[to_proc], %w[to_proc], (%w[select find_all] + MethodAliases.aliases_for(:hash, 'select')), %w[reject], MethodAliases.equivalent_names(:hash, 'select!'),
      %w[reject!], MethodAliases.equivalent_names(:hash, 'value?'), %w[__vm_hash_find], (MethodAliases.equivalent_names(:hash, '[]=') + %w[__vm_hash_store]),
      MethodAliases.equivalent_names(:hash, 'key?'), %w[==], %w[eql?], %w[merge], %w[rehash],
      %w[==], %w[eql?], %w[downto], [], %w[include], %w[prepend], %w[upto], %w[step],
      %w[each], %w[min], %w[max], [], [], [], [], [], [],
      %w[assoc], %w[rassoc], %w[uniq], %w[uniq!], %w[-], %w[|], %w[&], %w[union],
      %w[difference], %w[intersection], %w[intersect?], %w[flatten], %w[compact!],
      %w[fetch], %w[fetch_values], %w[fill], %w[reverse_each], %w[rotate], %w[rotate!],
      %w[reject!], %w[keep_if], MethodAliases.equivalent_names(:array, 'select!'), %w[insert], %w[bsearch], %w[values_at],
      %w[to_h], %w[dig], %w[slice!], %w[transpose], %w[product], %w[deconstruct], %w[rfind],
      %w[<=>], %w[__vm_array_tuples], %w[permutation], %w[combination],
      %w[repeated_permutation], %w[repeated_combination], ['[]'], MethodAliases.equivalent_names(:hash, 'merge!'),
      %w[values_at], %w[compact], %w[compact!], %w[delete_if], %w[flatten], %w[invert],
      %w[keep_if], %w[<=], %w[<], %w[>=], %w[>], %w[dig], %w[transform_keys],
      %w[transform_keys!], %w[transform_values], %w[transform_values!], %w[slice],
      %w[slice!], %w[except],
      ['chars'],['each_char'],MethodAliases.equivalent_names(:string, 'codepoints'),[],['chr'],['lines'],['start_with?'],['end_with?'],['slice!'],['insert'],['prepend'],['__vm_string_justify'],['ljust'],['rjust'],['center'],['partition'],['rpartition'],['hex'],['oct'],['delete_prefix'],['delete_prefix!'],['delete_suffix'],['delete_suffix!'],['+@'],['-@'],['upto'],[],[],['clone'],
      ['drop'], [], ['drop_while'], [], ['take'], [], ['take_while'], [], ['each_cons'], [], ['each_slice'], [], ['group_by'], [], ['first'], [], ['count'], [], ['flat_map'], [], ['max_by'], [], ['min_by'], [], ['minmax'], [], ['minmax_by'], [], ['none?'], [], ['one?'], [], ['all?'], [], ['any?'], [], ['each_with_object'], [], ['reverse_each'], [], ['cycle'], [], ['find_index'], [], ['zip'], [], ['to_h'], [], ['filter_map'], [], ['tally'], [], ['grep_v'], [], ['each_entry'], [], ['tap'], ['to_a'], ['to_h'], ['to_i'], ['to_f'], ['Array'], ['Hash'], ['String'], ['Integer'], ['Float'], ['curry'], [], [], [], ['<<'], [], ['>>'], [], ['sprintf','format','__sprintf'], ['%'], ['each'], ['each_pair'], ['select'], ['=='], ['inspect','to_s'], ['dig'], ['values_at'], ['remove_method'], [], ['undef_method'], [], ['find','detect'], [], ['__case_eqq'], ['__vm_splat'], ['__pat_values'], ['__except'], ['`'], ['__vm_hash_add'], ['catch'], ['throw'], ['method'], ['to_proc'], [], ['<<'], [], ['>>'], [], ['UncaughtThrowError'], ['include'], ['first'], [], ['last'], ['min'], [], ['max'], [], ['cover?'], ['overlap?'], ['__empty_range?'], ['size'], ['capitalize'], ['downcase'], ['upcase'], ['casecmp'], ['casecmp?'], ['clamp'], ['initialize'], ['initialize_copy'], ['=='], ['eql?'], ['inspect','to_s'], ['!=']
    ].freeze
    IMPLIED = {'GETIDX'=>['[]'], 'GETIDX0'=>['[]'], 'SETIDX'=>['[]='],
               'EQ'=>['=='], 'LT'=>['<'], 'LE'=>['<='], 'GT'=>['>'], 'GE'=>['>='],
               'SUB'=>['-'], 'ARYCAT'=>['__vm_splat'], 'HASHADD'=>['__vm_hash_add']}.freeze

    # These roots can only be entered through feature-gated native dispatch.
    # A matching name in another class must not revive an unavailable family.
    ROOT_FEATURES = {65..65 => 'op_range_each',
                     223..223 => 'chiburu_core_223',
                     224..224 => 'chiburu_core_224',
                     225..225 => 'chiburu_core_225',
                     226..226 => 'chiburu_core_226',
                     227..227 => 'chiburu_core_227',
                     236..237 => 'op_sprintf'}.freeze

    # These Array entry points are implemented directly by native ops. Once the
    # native entry is selected, retaining the same Ruby core body only grows the
    # closure and can pull unrelated element/hash comparison helpers.
    NATIVE_SHADOWED_ROOTS = {57 => 'op_array_equal',
                             58 => 'op_array_eql',
                             66 => 'op_array_min',
                             67 => 'op_array_max'}.freeze

    # Owners for internal bodies whose public method names overlap with other
    # classes. Ownerless entries are intentionally conservative (Enumerable,
    # Comparable, Kernel/language helpers, etc.).
    ROOT_OWNERS = begin
      owners = {}
      assign = ->(indices, *values) { indices.each { |index| owners[index] = values.freeze } }
      assign.call([0], :array, :hash)
      assign.call([1, 59, 63], :integer)
      assign.call((2..6).to_a + (8..30).to_a + (57..58).to_a + (66..67).to_a + (74..111).to_a, :array)
      assign.call((31..33).to_a + (133..161).to_a + [237], :string)
      assign.call([34], :array, :array_class)
      assign.call((35..56).to_a + (113..132).to_a, :hash)
      assign.call([112], :hash_class)
      assign.call([60] + (228..235).to_a, :proc)
      assign.call([61, 62] + (245..248).to_a, :module)
      assign.call([64], :integer, :float)
      assign.call([65] + (268..278).to_a, :range)
      assign.call((219..222).to_a, :nil)
      assign.call((238..244).to_a, :struct)
      assign.call((279..283).to_a, :symbol)
      assign.call((285..290).to_a, :data)
      owners.freeze
    end

    DIRECT_IMPLIED = {'ARYCAT'=>['__vm_splat'], 'HASHADD'=>['__vm_hash_add']}.freeze

    def self.flags(rite, runtime, flags, hash_key_types: nil, application_roots: true, application_owners: nil)
      graph=JSON.parse(File.read(File.join(runtime, 'core/iteration-enumerable-calls.json')))
      set_names=JSON.parse(File.read(File.join(runtime, 'core/set-method-names.json')))
      enum_start=NAMES.size+set_names.size
      method_names=NAMES + set_names + JSON.parse(File.read(File.join(runtime, 'core/enumerator-method-names.json')))
      raise 'internal method map needs updating' unless graph.size==method_names.size
      raw_symbols=method_names.flatten.select { |name| rite.bytes.include?([name.bytesize].pack('n')+name+"\0") }.to_set
      usage = rite.respond_to?(:receiver_method_usage) ? rite.receiver_method_usage : nil
      unresolved_lookup = rite.respond_to?(:calls) && rite.calls.any? do |call|
        call[:method].nil? || (Chiburu::Rite::NAMED_METHOD_LOOKUPS.include?(call[:method]) && call[:dynamic_name].nil?)
      end
      symbol_block = rite.respond_to?(:calls) && rite.respond_to?(:names) && rite.names.include?('LOADSYM') &&
        rite.calls.any? { |call| call[:block_argument] && !call[:literal_block] }
      conservative_roots = usage.nil? || unresolved_lookup || symbol_block
      global_roots = rite.names.flat_map { |name| DIRECT_IMPLIED.fetch(name, []) }.to_set
      conservative_symbols = raw_symbols | rite.names.flat_map { |name| IMPLIED.fetch(name, []) }.to_set
      active_names=method_names.each_with_index.map { |names,index| ((285..290).include?(index) && !flags.include?("op_data")) || (index >= NAMES.size && index < enum_start && !flags.include?("op_set")) || (index >= enum_start && !flags.include?("op_enumerator")) || ((238...245).include?(index) && !flags.include?("op_struct")) || (268..278).include?(index) ? [] : names }
      ROOT_FEATURES.each do |indices, feature|
        indices.each { |index| active_names[index] = [] } unless flags.include?(feature)
      end
      NATIVE_SHADOWED_ROOTS.each do |index, feature|
        active_names[index] = [] if flags.include?(feature)
      end

      owner_for = lambda do |index|
        if index >= enum_start
          [:enumerator, :enumerator_class]
        elsif index >= NAMES.size
          [:set, :set_class]
        else
          ROOT_OWNERS[index]
        end
      end
      root_contexts_for_usage = lambda do |index, names, method_usage|
        contexts=Set.new
        next contexts if names.empty?
        owners=owner_for.call(index)
        unknown=method_usage.fetch(:unknown, Set.new) | method_usage.fetch(:self, Set.new)
        unless (unknown & names).empty?
          contexts.merge(owners || [:unknown])
          next contexts
        end
        if owners
          owners.each { |owner| contexts << owner unless (method_usage.fetch(owner, Set.new) & names).empty? }
        else
          method_usage.each { |owner,called| contexts << owner unless (called & names).empty? }
        end
        contexts
      end
      default_contexts = lambda do |index|
        owners=owner_for.call(index)
        Set.new(owners || [:unknown])
      end
      application_contexts = lambda do |index, names|
        return Set.new if names.empty?
        # Opcode helpers have no receiver owner. Closed-world owner filtering
        # must not suppress ARYCAT's conversion or HASHADD's language helper.
        return default_contexts.call(index) unless (names & global_roots.to_a).empty?
        if application_owners
          allowed = Set.new(Array(application_owners).map(&:to_sym))
          owners = owner_for.call(index)
          return Set.new unless owners
          unknown = if usage
            usage.fetch(:unknown, Set.new) | usage.fetch(:self, Set.new)
          else
            raw_symbols
          end
          contexts = Set.new
          owners.each do |owner|
            next unless allowed.include?(owner)
            called = (usage ? usage.fetch(owner, Set.new) : Set.new) | unknown
            contexts << owner unless (called & names).empty?
          end
          return contexts
        end
        if conservative_roots
          return (names & conservative_symbols.to_a).empty? ? Set.new : default_contexts.call(index)
        end
        return default_contexts.call(index) unless (names & global_roots.to_a).empty?
        root_contexts_for_usage.call(index, names, usage)
      end

      # Explicit snapshot roots participate in the same child/name closure.
      selected=Set.new
      selected_contexts=Hash.new { |h,key| h[key]=Set.new }
      select_root = lambda do |index, contexts|
        contexts=Set.new(contexts)
        contexts=default_contexts.call(index) if contexts.empty?
        selected << index
        selected_contexts[index].merge(contexts)
      end
      flags.grep(/\Achiburu_core_/).each do |flag|
        index=Integer(flag.delete_prefix("chiburu_core_"))
        select_root.call(index, default_contexts.call(index))
      end
      if application_roots
        active_names.each_with_index do |names,index|
          contexts=application_contexts.call(index,names)
          select_root.call(index,contexts) unless contexts.empty?
        end
      end

      # Actual calls inside selected core IREPs also carry receiver owners. This
      # prevents Array#==, for example, from reviving Hash#== merely because the
      # public method names are identical. Old graphs without method metadata
      # keep the previous conservative symbol behavior.
      metadata_symbols=Set.new(global_roots)
      if flags.include?("op_enumerator")
        synthetic=Hash.new { |h,key| h[key]=Set.new }
        synthetic[:enumerator].merge(%w[initialize initialize_copy])
        active_names.each_with_index do |names,i|
          contexts=root_contexts_for_usage.call(i,names,synthetic)
          select_root.call(i,contexts) unless contexts.empty?
        end
      end
      if flags.include?("op_enum_auto")
        active_names.each_with_index { |names,i| select_root.call(i,default_contexts.call(i)) if names.include?("__vm_enum_wrap") }
      end
      [285,286].each { |i| select_root.call(i,[:data]) } if flags.include?("op_data")
      if flags.include?("op_set")
        synthetic=Hash.new { |h,key| h[key]=Set.new }
        synthetic[:set].merge(%w[initialize initialize_copy])
        active_names.each_with_index do |names,i|
          contexts=root_contexts_for_usage.call(i,names,synthetic)
          select_root.call(i,contexts) unless contexts.empty?
        end
      end
      (68..73).each { |i| select_root.call(i,default_contexts.call(i)) } if flags.include?('op_comparable')
      string_minmax = usage.nil? ? (raw_symbols.include?("min") || raw_symbols.include?("max")) : rite.receiver_calls?(:string, %w[min max])
      [159,160].each { |i| select_root.call(i,[:string]) } if string_minmax
      select_root.call(60,[:proc]) if flags.include?('op_proc_subclass')
      [43,44].each { |i| select_root.call(i,default_contexts.call(i)) } if symbol_block

      processed_contexts=Hash.new { |h,key| h[key]=Set.new }
      legacy_symbols=Set.new
      loop do
        pending=selected.filter_map do |index|
          contexts=selected_contexts[index] - processed_contexts[index]
          [index,contexts] unless contexts.empty?
        end
        pending.each do |index,contexts|
          node=graph.fetch(index)
          processed_contexts[index].merge(contexts)
          node.fetch('children').each { |child| select_root.call(child,contexts) }
          metadata_symbols.merge(node.fetch('symbols'))
          direct=node.fetch('opcodes').flat_map { |name| DIRECT_IMPLIED.fetch(name, []) }.to_set
          unless direct.empty?
            active_names.each_with_index do |names,i|
              select_root.call(i,default_contexts.call(i)) unless (names & direct.to_a).empty?
            end
          end
          methods=node['methods']
          if methods
            method_usage=Hash.new { |h,key| h[key]=Set.new }
            methods.each { |owner,names| method_usage[owner.to_sym].merge(names) }

            # The legacy per-owner summary can be conservative even when every
            # call site for a method has a finite receiver set. Promote only
            # when *all* typed call sites agree that the receiver is known.
            # A single unknown site keeps the old conservative root behavior.
            typed_calls = Array(node['typed_calls'])
            method_usage[:unknown].dup.each do |name|
              calls = typed_calls.select { |call| call['method'] == name }
              next if calls.empty?
              receivers = calls.flat_map { |call| Array(call['receiver']) }.map(&:to_sym).uniq
              next if receivers.empty? || receivers.include?(:unknown) || receivers.include?(:self)
              method_usage[:unknown].delete(name)
              receivers.each { |owner| method_usage[owner].add(name) }
            end

            if [50, 51].include?(index) && hash_key_types && !hash_key_types.include?(:unknown)
              key_methods = method_usage[:unknown] & Set.new(%w[hash eql? equal?])
              unless key_methods.empty?
                method_usage[:unknown].subtract(key_methods)
                hash_key_types.each { |owner| method_usage[owner.to_sym].merge(key_methods) }
              end
            end
            if method_usage.key?(:self)
              self_calls=method_usage.delete(:self)
              contexts.each { |owner| method_usage[owner].merge(self_calls) }
            end
            active_names.each_with_index do |names,i|
              root_contexts=root_contexts_for_usage.call(i,names,method_usage)
              select_root.call(i,root_contexts) unless root_contexts.empty?
            end
          else
            legacy_symbols.merge(node.fetch('symbols'))
            legacy_symbols.merge(node.fetch('opcodes').flat_map { |name| IMPLIED.fetch(name, []) })
          end
        end
        unless legacy_symbols.empty?
          active_names.each_with_index do |names,index|
            select_root.call(index,default_contexts.call(index)) unless (names & legacy_symbols.to_a).empty?
          end
        end
        break if selected.all? { |index| (selected_contexts[index] - processed_contexts[index]).empty? }
      end
      metadata_symbols.merge(legacy_symbols)
      symbols=metadata_symbols
      selected.sort.map { |index| "chiburu_core_#{index}" } + (flags.include?("op_enumerator") && symbols.include?("__vm_enum_resume") ? ["op_enum_external"] : [])
    end
  end
end
