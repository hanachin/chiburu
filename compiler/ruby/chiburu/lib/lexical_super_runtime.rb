# frozen_string_literal: true
require_relative 'closure_values'; require_relative 'native_folded_recipe_ir'; require_relative 'lexical_super_native_ir'
module ChiburuPrototype
  # Preserve the lexical method identity independently of receiver rebinding.
  # No reachability authority is granted by this runtime transformation.
  module LexicalSuperRuntime
    def self.replace_once(text, from, to)
      raise Unsupported, "lexical super runtime marker changed: #{from[0,70]}" unless text.scan(Regexp.new(Regexp.escape(from))).length == 1
      text.sub(from, to)
    end

    def self.function(text, name)
      start = text.index("(func $#{name} ")
      finish = start && text.index("\n(func ", start + 1)
      raise Unsupported, "lexical super runtime function missing: #{name}" unless start
      finish ||= text.length
      body = yield text[start...finish]
      text[0...start] + body + text[finish..]
    end

    def self.apply(text, snapshot:, offsets:, symbols:)
      # vm_closure records carry lexical-super identity in ObjectShellNativeIR.
      # ProcRuntime emits lexical identity copies in its typed records.
      {
        'vm_object_call_closure' => ['(local.get $p)', '(local.set $old_scope', '(local.get $s) (local.get $v) (local.get $t))'],
        'vm_object_eval' => ['(i32.wrap_i64 (local.get $block))', '(call $vm_exec ', '(if (i32.eq (local.get $s) (i32.const 3))'],
        'vm_object_class_new' => ['(i32.wrap_i64 (local.get $block))', '(call $vm_exec ', '(call $vm_object_store_visibility (local.get $owner) (i32.const 0) (local.get $visibility))']
      }.each do |name, (pointer, enter, leave)|
        next if text.include?('{{native_object_runtime_fields}}')
        text = function(text, name) do |body|
          body = replace_once(body, '(local $old_scope i32)', '(local $lexical_super_old i64) (local $old_scope i32)')
          body = replace_once(body, enter, "(local.set $lexical_super_old (call $vm_lexical_super_enter #{pointer})) " + enter)
          replace_once(body, leave, '(call $vm_lexical_super_restore (local.get $lexical_super_old)) ' + leave)
        end
      end
      text + helper_fields(snapshot:snapshot,offsets:offsets,symbols:symbols)
    end

    def self.continuations(text)
      return text unless text.include?('(func $vm_suspend_frame ')
      function(text, 'vm_resume') do |body|
        body = replace_once(body, '(local $p i32)', '(local $lexical_super_old i64) (local $p i32)')
        body = replace_once(body, '(call $vm_exec ', '(local.set $lexical_super_old (call $vm_lexical_super_enter (local.get $frame))) (call $vm_exec ')
        marker = '(i32.load offset=20 (local.get $p))))'
        replacement = '(i32.load offset=20 (local.get $p))) (local.set $t) (local.set $v) (local.set $s) (call $vm_lexical_super_restore (local.get $lexical_super_old)) (local.get $s) (local.get $v) (local.get $t))'
        replace_once(body, marker, replacement)
      end
    end

    def self.frames(text)
      marker = '(i64.store offset=24 (local.get $frame) (local.get $block))'
      return text unless text.include?(marker)
      replace_once(text, marker, marker + ' (call $vm_lexical_super_save (local.get $frame) (call $vm_lexical_super_current))')
    end
    def self.helper_fields(snapshot:,offsets:,symbols:) = LexicalSuperNativeIR.helper_fields(snapshot:snapshot,offsets:offsets,symbols:symbols)
  end
end
