# frozen_string_literal: true
require_relative 'native_folded_recipe_ir'

module ChiburuPrototype
  # Structural StringRuntime builtin stage. Every selector arm is represented
  # as folded nodes before vm_send is written; this deliberately does not
  # inspect or generate WAT text.
  module StringRuntimeBuiltinsIR
    LOCAL_NAMES = {0=>'self',1=>'name',2=>'argv',3=>'argc',4=>'parent',5=>'block',6=>'id',7=>'p',8=>'kind',9=>'init_value',10=>'v',11=>'s',12=>'t'}.freeze
    ARITIES = {'__string_succ_info'=>1,'__string_unicode_case'=>1,'__string_bytesize'=>0,'__string_char_slice'=>2,'__string_codepoint'=>1,'__string_utf8_chr'=>1,'__string_binary_copy'=>0,'__string_binary?'=>0,'__string_ascii?'=>0,'__string_force_encoding'=>1,'__string_decode'=>1,'__string_length'=>0,'__string_byte'=>1,'__string_setbyte'=>2,'__string_slice'=>2,'__string_replace'=>1,'__string_mutable'=>0,'__string_add'=>1,'__string_chr'=>1,'__string_encode'=>2,'__string_empty'=>0}.freeze

    def builtins_ir
      own=[]
      StringRuntime::PRIMITIVES.each do |selector|
        next if @trim && !@dynamic_names && !@required_builtins.include?(selector)
        @symbol_ids[selector] ||= @symbol_ids.values.max+1
        own.concat(string_selector_arm(selector))
      end
      own.concat(string_conversion_arm('__to_str'))
      own.concat(string_new_arm)
      own.concat(string_try_to_str_arm)
      own+super
    end

    private
    def sn(op,args=[],children=[],bodies=[],results=[])
      {'op'=>op,'arguments'=>args,'children'=>children,'bodies'=>bodies,'results'=>results}
    end
    def sg(n) = sn('local_get',[n.to_s])
    def sc32(n) = sn('i32_const',[n])
    def sc64(n) = sn('i64_const',[n])
    def sop(op,*children) = sn(op,[],children)
    def scall(id,*children) = sn('call',[id],children)
    def sload(op,local,offset=0) = sn(op,[offset,op.start_with?('i64') ? 8 : 4],[sg(local)])
    def sbranch(condition,body) = sn('if',[],[condition],[body])
    def sret(*values) = [sn('return',[],[sc32(0),*values,sc64(0)])]
    def serr(klass) = [sn('return',[],[sc32(1),scall('vm_error',sc32(klass)),sc64(0)])]
    def sset(local,value) = sn('local_set',[local.to_s],[value])
    def sarity(n) = [sbranch(sop('i32_ne',sg(:argc),sc32(n)),serr(argument_error_class))]
    def sarm(selector,body,kind: true)
      cond=sop('i32_eq',sg(:name),sc32(@symbol_ids.fetch(selector)))
      cond=sop('i32_and',sop('i32_eq',sg(:kind),sc32(1)),cond) if kind
      [sbranch(cond,body)]
    end
    def string_selector_arm(name)
      arity=ARITIES.fetch(name)
      value=case name
      when '__string_succ_info' then scall('vm_string_succ_info',sg(:self),sload('i64_load',:argv))
      when '__string_length' then scall('vm_string_char_length',sg(:self))
      when '__string_bytesize' then sop('i64_or',sop('i64_shl',sn('i64_extend_i32_u',[],[sload('i32_load',:p,32)]),sc64(3)),sc64(1))
      when '__string_empty' then sop('select',sc64(6),sc64(2),sop('i32_eqz',sload('i32_load',:p,32)))
      when '__string_byte' then scall('vm_string_byte',sg(:self),sload('i64_load',:argv))
      when '__string_ascii?' then sop('select',sc64(6),sc64(2),sop('i32_and',sload('i32_load',:p,4),sc32(8)))
      when '__string_binary?' then sop('select',sc64(6),sc64(2),sop('i32_and',sload('i32_load',:p,4),sc32(4)))
      when '__string_force_encoding' then scall('vm_string_force_encoding',sg(:self),sload('i64_load',:argv))
      when '__string_binary_copy' then scall('vm_string_binary_copy',sg(:self))
      when '__string_char_slice' then scall('vm_string_char_slice',sg(:self),sload('i64_load',:argv),sload('i64_load',:argv,8))
      when '__string_slice' then scall('vm_string_slice',sg(:self),sload('i64_load',:argv),sload('i64_load',:argv,8))
      when '__string_utf8_chr' then scall('vm_string_utf8_chr',sload('i64_load',:argv))
      when '__string_mutable' then sg(:self)
      when '__string_add' then scall('vm_string_add',sg(:self),sload('i64_load',:argv))
      when '__string_chr' then scall('vm_string_chr',sload('i64_load',:argv))
      end
      body=sarity(arity)
      if %w[__string_mutable __string_replace __string_setbyte].include?(name)
        body << sbranch(sop('i32_and',sload('i32_load',:p,4),sc32(1)),serr(frozen_error_class))
      end
      case name
      when '__string_unicode_case'
        body << sn('return',[],[scall('vm_string_unicode_case',sg(:self),sn('i32_wrap_i64',[],[sop('i64_shr_s',sload('i64_load',:argv),sc64(3))]))])
      when '__string_codepoint'
        body << sn('return',[],[scall('vm_string_codepoint',sg(:self),sload('i64_load',:argv))])
      when '__string_decode'
        body << sn('return',[],[sc32(0),scall('vm_string_decode_array',sg(:self),sload('i64_load',:argv)),sc64(0)])
      when '__string_setbyte'
        body << sn('return',[],[scall('vm_string_setbyte',sg(:self),sload('i64_load',:argv),sload('i64_load',:argv,8))])
      when '__string_encode'
        body << sn('return',[],[scall('vm_string_encode',sg(:self),sload('i64_load',:argv),sload('i64_load',:argv,8))])
      when '__string_replace'
        body << sbranch(sop('i32_ne',scall('vm_kind',sload('i64_load',:argv)),sc32(1)),serr(type_error_class))
        body << sn('return',[],[sc32(0),scall('vm_string_replace',sg(:self),sload('i64_load',:argv)),sc64(0)])
      else
        body << sn('return',[],[sc32(0),value,sc64(0)])
      end
      sarm(name,body)
    end
    def string_conversion_arm(selector)
      body=[]
      body << sbranch(sop('i32_lt_s',scall('vm_lookup',scall('vm_class',sg(:self)),sc32(@symbol_ids.fetch('to_str'))),sc32(0)),serr(type_error_class))
      body.concat([scall('vm_send',sg(:self),sc32(@symbol_ids.fetch('to_str')),sc32(0),sc32(0),sg(:parent),sc64(0)),sn('local_set',['t']),sn('local_set',['v']),sn('local_set',['s'])])
      body << sbranch(sg(:s),[sn('return',[],[sg(:s),sg(:v),sg(:t)])])
      body << sbranch(sop('i32_ne',scall('vm_kind',sg(:v)),sc32(1)),serr(type_error_class))
      body << sn('return',[],[sc32(0),sg(:v),sc64(0)])
      sarm(selector,body,kind:false)
    end
    def string_new_arm
      condition=sop('i32_and',sop('i32_eq',sg(:kind),sc32(11)),sop('i32_and',sop('i32_eq',sg(:name),sc32(@symbol_ids.fetch('new'))),scall('vm_object_class_has_base',sload('i32_load',:p,32),sc32(string_class))))
      body=[sbranch(sop('i32_gt_u',sg(:argc),sc32(1)),serr(argument_error_class)),sset(:v,scall('string_copy',sc32(0),sc32(0))),sn('i32_store',[8,4],[sn('i32_wrap_i64',[],[sg(:v)]),sload('i32_load',:p,32)])]
      convert=[scall('vm_send',sload('i64_load',:argv),sc32(@symbol_ids.fetch('__to_str')),sc32(0),sc32(0),sg(:parent),sc64(0)),sn('local_set',['t']),sn('local_set',['init_value']),sn('local_set',['s']),sbranch(sg(:s),[sn('return',[],[sg(:s),sg(:init_value),sg(:t)])]),sn('drop',[],[scall('vm_string_replace',sg(:v),sg(:init_value))])]
      body << sbranch(sg(:argc),convert)
      body << sn('return',[],[sc32(0),sg(:v),sc64(0)])
      [sbranch(condition,body)]
    end
    def string_try_to_str_arm
      body=[sbranch(sg(:argc),serr(argument_error_class)),sbranch(sop('i32_eq',sg(:kind),sc32(1)),[sn('return',[],[sc32(0),sg(:self),sc64(0)])]),sn('return',[],[scall('vm_core_try_conversion',sg(:self),sc32(@symbol_ids.fetch('to_str')),sc32(1),sg(:parent))])]
      sarm('__string_try_to_str',body,kind:false)
    end
  end
end
