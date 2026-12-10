# frozen_string_literal: true
# Append a returning operation adapter at the structural Assembly IR boundary.
# Add method entry guards only when the primary publishes AOT method bodies.
require 'json'
require 'digest'
require 'fileutils'
require_relative 'relative_vm_image'
require_relative '../host/compiler_entry'

module ChiburuFullVMProvider
  IR=ChiburuPrototype::ModuleIR
  class << self
    attr_accessor :proof, :canonical, :aot_string_methods
    def node(op,*children,args:[])
      {'op'=>op,'arguments'=>args,'children'=>children,'bodies'=>[],'results'=>[]}
    end
    def c(value,type='i32'); node(type+'_const',args:[value]);end
    def get(name);node('local_get',args:[name]);end
    def call(name,*values);node('call',*values,args:[name]);end
    def set(name,value);node('local_set',value,args:[name]);end
    def op(name,*values);node('i32_'+name,*values);end
    def ret(*values);node('return',*values);end
    def check(condition,body)
      node('if',condition).merge('bodies'=>[body])
    end
    ARRAY_ARITY = {'push'=>1, '<<'=>1, 'clear'=>0, 'pop'=>0, 'shift'=>0}.freeze

    def array_adapters(sites, symbols, restored)
      return [] if sites.empty?
      origins = proof.fetch('array_origins', {})
      open_saved = origins.map do |site, id|
        raise 'invalid saved Array site' unless sites.fetch(site) == 'open'
        check(op('eq',get('site'),c(Integer(site))),[ret(c(restored.offsets.fetch(id)),c(0))])
      end
      create = {'kind'=>'function','id'=>'returning_array_new','exports'=>['returning_array_new'],
        'params'=>[['site','i32'],['count','i32']], 'results'=>%w[i32 i32], 'locals'=>[['v','i64']],
        'body'=>open_saved+[check(op('gt_u',get('count'),c(4096)),[node('unreachable')]),
          set('v',call('new_array',get('count'))),node('i32_wrap_i64',get('v')),call('vm_array_data',get('v'))]}
      body = [set('symbol',c(-1))]
      sites.each do |site, name|
        next if name == 'open' && origins.key?(site)
        arity = ARRAY_ARITY.fetch(name)
        body << check(op('eq',get('site'),c(Integer(site))), [
          set('symbol',c(symbols.fetch(name))), set('argc',c(arity))])
      end
      body += [check(op('eq',get('symbol'),c(-1)),[node('unreachable')]),
        check(get('argc'),[set('argv',call('alloc',c(8))),node('i64_store',get('argv'),get('arg'),args:[0,8])]),
        call('vm_send',node('i64_extend_i32_u',get('ref')),get('symbol'),get('argv'),get('argc'),c(0),c(0,'i64')),
        node('drop'),node('local_set',args:['value']),node('local_set',args:['status']),get('status'),get('value')]
      invoke = {'kind'=>'function','id'=>'returning_array_call','exports'=>['returning_array_call'],
        'params'=>[['site','i32'],['ref','i32'],['arg','i64']], 'results'=>%w[i32 i64],
        'locals'=>[['symbol','i32'],['argc','i32'],['argv','i32'],['status','i32'],['value','i64']], 'body'=>body}
      [create,invoke]
    end

    def string_adapter(sites, symbols, gen)
      selector=symbols.fetch('public_send')
      conditions=sites.map{|site|op('eq',get('site'),c(site))}
      allowed=conditions.reduce{|a,b|op('or',a,b)}
      body=[check(op('eqz',allowed),[node('unreachable')])]
      encoded=proof['returning_encoding_abi']==1
      %w[r s].each do |prefix|
        p=get(prefix+'p');n=get(prefix+'n');size=op('shl',node('memory_size'),c(16))
        body << check(op('or',op('gt_u',p,size),op('gt_u',n,op('sub',size,p))),[node('unreachable')])
      end
      copy_string=lambda do |prefix,destination|
        nodes=[set(destination,call('string_copy',get(prefix+'p'),get(prefix+'n')))]
        if encoded
          mode=get(prefix+'e');ptr=node('i32_wrap_i64',get(destination))
          nodes.unshift(check(op('eqz',op('or',op('eq',mode,c(0)),op('or',op('eq',mode,c(4)),op('eq',mode,c(8))))),[node('unreachable')]))
          nodes << node('i32_store',ptr,op('or',op('and',node('i32_load',ptr,args:[4,4]),c(-13)),mode),args:[4,4])
        end
        nodes
      end
      failure=lambda{|status|ret(*([c(status),c(0),c(0)]+(encoded ? [c(0)] : [])))}
      rescue_site=proof['rescue_site']
      raised=[]
      if rescue_site
        site=rescue_site.fetch('site')
        class_id=gen.send(:cid,rescue_site.fetch('class'))
        raise 'invalid returning rescue site' unless encoded && sites.include?(site) && class_id.positive?
        exception=get('value')
        guard=op('and',op('eq',get('status'),c(1)),op('eq',get('site'),c(site)))
        ptr=node('i32_wrap_i64',exception)
        msg=get('message')
        message_ptr=node('i32_wrap_i64',msg)
        raised=[check(guard,[
          check(op('ne',call('vm_kind',exception),c(7)),[failure.call(1)]),
          check(op('eqz',call('vm_class_descendant',call('vm_class',exception),c(class_id))),[failure.call(1)]),
          set('message',node('i64_load',ptr,args:[32,8])),
          check(op('ne',call('vm_kind',msg),c(1)),[failure.call(1)]),
          ret(c(3),call('vm_string_data',msg),node('i32_load',message_ptr,args:[32,4]),
            op('and',node('i32_load',message_ptr,args:[4,4]),c(12)))])]
      end
      result=[c(0),call('vm_string_data',get('value')),node('i32_load',node('i32_wrap_i64',get('value')),args:[32,4])]
      result << op('and',node('i32_load',node('i32_wrap_i64',get('value')),args:[4,4]),c(12)) if encoded
      body += copy_string.call('r','receiver')+[set('selector',c(0,'i64')),
        check(get('sp'),copy_string.call('s','selector')),
        set('argv',call('alloc',c(8))),node('i64_store',get('argv'),get('selector'),args:[0,8]),
        call('vm_send',get('receiver'),c(selector),get('argv'),c(1),c(0),c(0,'i64')),
        node('local_set',args:['target']),node('local_set',args:['value']),node('local_set',args:['status']),
        *raised, check(get('status'),[failure.call(1)]),
        check(op('ne',call('vm_kind',get('value')),c(1)),[failure.call(2)]),ret(*result)]
      name=encoded ? 'dynamic_invoke_encoded' : 'dynamic_invoke'
      params=encoded ? %w[site rp rn re sp sn se] : %w[site rp rn sp sn]
      {'kind'=>'function','id'=>name,'exports'=>[name],
        'params'=>params.map{|n|[n,'i32']},'results'=>['i32']*(encoded ? 4 : 3),
        'locals'=>[['receiver','i64'],['selector','i64'],['argv','i32'],['status','i32'],['value','i64'],['target','i64']]+
          (rescue_site ? [['message','i64']] : []), 'body'=>body}
    end

    def link_aot_string_methods(fields, gen)
      return fields if aot_string_methods.empty?
      abi = proof.fetch('aot_string_method_abi', 1)
      snapshot = gen.instance_variable_get(:@snapshot)
      ids = aot_string_methods.group_by { |method| method.fetch('arity', 0) }.transform_values do |methods|
        methods.map do |method|
          key = 'String#' + method.fetch('selector')
          id = method.fetch('irep')
          raise 'AOT method body mismatch' unless snapshot.fetch('core_methods')[key] == id
          id
        end.uniq
      end
      supported_arities = abi == 2 ? [0, 1] : [0]
      raise 'unsupported AOT String method arity' unless (ids.keys - supported_arities).empty?
      string = gen.send(:cid, 'String')
      raise 'AOT String class missing' unless string.positive?
      receiver = get('self')
      zero = c(0, 'i64')
      guards = ids.transform_values do |group|
        group.map { |id| op('eq', get('id'), c(id)) }.reduce { |first, rest| op('or', first, rest) }
      end
      matches = guards.map { |arity, guard| op('and', guard, op('eq', get('argc'), c(arity))) }
      shape = [op('eq', get('owner'), c(string)),
        node('i64_eqz', get('block')), node('i64_eqz', get('body'))].reduce { |first, rest| op('and', first, rest) }
      string_kind = op('eq', call('vm_kind', receiver), c(1))
      dispatch = op('eq', call('vm_object_dispatch_class', receiver), c(string))
      length = node('i32_load', node('i32_wrap_i64', receiver), args:[32,4])
      address = ChiburuRelativeVMImage::SHARED_ADDRESS
      kind = get('aot_kind')
      value = get('aot_value')
      integer = get('aot_integer')
      complete = ->(result) { ret(c(0), result, zero) }
      invoke = ->(data, argument) do
        args = [get('id'), length]
        args.concat([data, argument]) if abi == 2
        [call('aot_string_method', *args), node('local_set', args:['aot_value']), node('local_set', args:['aot_kind'])]
      end
      fast = []
      fast << check(op('eqz', get('argc')), invoke.call(c(0), zero)) if guards.key?(0)
      if guards.key?(1)
        # Coercion and the Ruby object stay in the VM. A plain Integer takes
        # the AOT path with a read-only, relocated slice and an unboxed value.
        tagged_integer = node('i64_eq', node('i64_and', integer, c(7, 'i64')), c(1, 'i64'))
        fast << check(op('eq', get('argc'), c(1)), [
          set('aot_integer', node('i64_load', get('args'), args:[0,8])),
          check(tagged_integer, invoke.call(call(address, call('vm_string_data', receiver)),
            node('i64_shr_s', integer, c(3, 'i64'))))])
      end
      fast += [
        check(op('eq', kind, c(1)), [complete.call(receiver)]),
        check(op('eq', kind, c(2)), [complete.call(node('i64_or',
          node('i64_shl', node('i64_extend_i32_u', value), c(3, 'i64')), c(1, 'i64')))]),
        check(op('eq', kind, c(3)), [complete.call(node('select', c(2, 'i64'), c(6, 'i64'), value))]),
        check(op('eq', kind, c(4)), [complete.call(zero)]),
        check(kind, [node('unreachable')])]
      dispatcher = fields.find { |field| field.style == :native && field.value['id'] == 'vm_object_exec_method' }
      raise 'missing Ruby method dispatcher' unless dispatcher
      body = dispatcher.value
      method_guard = matches.reduce { |first, rest| op('or', first, rest) }
      call_aot = check(op('and', method_guard, shape), [check(string_kind, [check(dispatch, fast)])])
      linked = IR::AssemblyField.new(:native, body.merge('locals' => body.fetch('locals') +
        [%w[aot_kind i32], %w[aot_value i32], %w[aot_integer i64]], 'body' => [call_aot] + body.fetch('body')))
      params = abi == 2 ? %i[i32 i32 i32 i64] : %i[i32 i32]
      import = IR::Function.new(id:'aot_string_method', params:params, results:%i[i32 i32],
        import:[ChiburuRelativeVMImage::NAME, 'call-string-method'])
      result = [IR::AssemblyField.new(:import, import)] + fields.map { |field| field == dispatcher ? linked : field }
      if guards.key?(1)
        result << IR::AssemblyField.new(:native, {'kind'=>'function', 'id'=>address,
          'params'=>[%w[pointer i32]], 'results'=>['i32'], 'locals'=>[], 'exports'=>[], 'body'=>[get('pointer')]})
      end
      result
    end

    def append(assembly,gen)
      self.canonical={'function_names'=>assembly.definitions.grep(IR::Function).map(&:id),
        'canonical_fields'=>assembly.fields.size,
        'canonical_wat_sha256'=>Digest::SHA256.hexdigest(IR::AssemblyWatWriter.new.write(assembly))}
      sites=proof.fetch('dynamic_sites')
      raise 'provider requires operation sites' if sites.empty?
      symbols=gen.instance_variable_get(:@symbol_ids)
      arrays=proof.fetch('array_sites',{})
      adapters=array_adapters(arrays, symbols, gen.instance_variable_get(:@restored))
      string_sites=sites.reject{|site|arrays.key?(site.to_s)}
      adapters << string_adapter(string_sites, symbols, gen) unless string_sites.empty?
      token=proof.fetch('prepared_sha256')[0,32].scan(/.{8}/).map{|h|h.to_i(16)}
      identity={'kind'=>'function','id'=>'__chiburu_provider_token','exports'=>['__chiburu_provider_token'],
        'params'=>[],'results'=>['i32']*4,'locals'=>[], 'body'=>token.map{|v|c(v>=2**31 ? v-2**32 : v)}}
      self.canonical['added_functions'] = adapters.size + 1 + (aot_string_methods.any? { |method| method.fetch('arity', 0) == 1 } ? 1 : 0)
      fields = link_aot_string_methods(assembly.fields, gen)
      IR::Assembly.new(fields+(adapters+[identity]).map{|f|IR::AssemblyField.new(:native,f)})
    end
  end
  module AssemblyExtension
    def assemble(gen)
      ChiburuFullVMProvider.append(super,gen)
    end
  end
end

source,core,compiled,destination,mode=ARGV
raise 'unknown VM image mode' unless [nil,'request-relative','standalone-rack','uri-operation','string-operation','time-operation'].include?(mode)
raise 'usage: full_vm_provider.rb prepared.json core.json compiled.json output-dir [mode]' unless destination
data=File.binread(source)
digest=Digest::SHA256.hexdigest(data)
operation=case mode
when 'uri-operation'
  require_relative 'uri_vm_operation'
  ChiburuWIT.singleton_class.prepend(ChiburuURIVMOperation)
  'returning_uri_decode'
when 'string-operation'
  require_relative 'string_vm_operation'
  ChiburuWIT.singleton_class.prepend(ChiburuStringVMOperation)
  'returning_string_swapcase'
when 'time-operation'
  require_relative 'time_vm_operation'
  ChiburuWIT.singleton_class.prepend(ChiburuTimeVMOperation)
  'vm_time_strftime'
end
standalone=mode=='standalone-rack' || operation
unless standalone
  proof=JSON.parse(File.read(compiled),max_nesting:false).fetch('proof')
  raise 'provider/source mismatch' unless digest==proof.fetch('prepared_sha256')
  raise 'VM operation proof required' unless %w[aot-with-vm returning-vm].include?(proof['execution_backend']) &&
    proof['request_replay']==false && proof['entry_fallback']==false
  ChiburuFullVMProvider.proof=proof
  ChiburuFullVMProvider.aot_string_methods = mode == 'request-relative' ? proof.fetch('aot_string_methods', []) : []
  if !ChiburuFullVMProvider.aot_string_methods.empty? && ![1, 2].include?(proof.fetch('aot_string_method_abi', 1))
    raise 'AOT String method ABI mismatch'
  end
  ChiburuWIT.singleton_class.prepend(ChiburuFullVMProvider::AssemblyExtension)
end

raw=JSON.parse(data,max_nesting:false)
program=ChiburuPrototype::RubyIR::Program.new(raw.fetch('snapshot',raw))
store=ChiburuPrototype::RubyIR::CoreBuildArtifact::Store.new(JSON.parse(File.read(core)),mrbc:ENV.fetch('MRBC'))
emission,manifest=ChiburuPrototype::RubyIR::CoreBuildArtifact.within(store) do
  ChiburuWIT.compile_prepared(program,release:false,execution:standalone ? :interpreter : :direct,reference_backtrace:standalone && !operation)
end
FileUtils.mkdir_p(destination)
wat = emission.to_s
if standalone
  File.write(File.join(destination,'full.wat'),wat)
  report=manifest.merge('reference'=>{'prepared_sha256'=>digest,'all_saved_ruby_bodies'=>program.snapshot.fetch('ireps').size,
    'entry'=>operation || 'wit_call','execution'=>'interpreter','image_layout'=>'standalone','request_replay'=>false})
  File.write(File.join(destination,'full.manifest.json'),JSON.generate(report)+"\n")
else
  relative=mode=='request-relative'
  wat=ChiburuRelativeVMImage.link(wat,digest) if relative
  File.write(File.join(destination,'full.wat'),wat)
  report=manifest.merge('provider'=>ChiburuFullVMProvider.canonical.merge(
    'prepared_sha256'=>digest,'dynamic_sites'=>proof.fetch('dynamic_sites'),'array_sites'=>proof.fetch('array_sites',{}),'array_origins'=>proof.fetch('array_origins',{}),
    'rescue_site'=>proof['rescue_site'], 'all_saved_ruby_bodies'=>program.snapshot.fetch('ireps').size,
    'aot_string_methods'=>ChiburuFullVMProvider.aot_string_methods,
    'aot_string_method_abi'=>proof['aot_string_method_abi'],
    'canonical_fields_unchanged'=>!relative,'canonical_assembly_preserved'=>ChiburuFullVMProvider.aot_string_methods.empty?,
    'image_layout'=>relative ? 'request-relative-v1' : 'standalone','rack_entry_called'=>false,'request_replay'=>false))
  File.write(File.join(destination,'full.manifest.json'),JSON.generate(report)+"\n")
  puts JSON.generate(report.fetch('provider').reject{|k,_|k=='function_names'})
end
