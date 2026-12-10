# frozen_string_literal: true
require 'json'
require 'digest'
require 'fileutils'
source_root = ENV.fetch('CHIBURU_SOURCE', File.expand_path('../../compiler/ruby', __dir__))
require File.join(source_root, 'host/compiler_entry')
require File.join(source_root, 'build/relative_vm_image')

# Compile the small typed exercise method from its saved instructions. The mutating
# Proc stays in the real VM. A getter Proc consisting of GETUPVAR/RETURN is inlined.
class AliasEntry
  include ChiburuWIT::WireIR
  def initialize(snapshot, name)
    @s = snapshot
    @name = name
  end

  def vm_adapter
    body = [set('argv',call('alloc',c(8))),n(:i64_store,0,8,children:[get('argv'),get('value')]),
            call('vm_proc_call',get('proc'),get('argv'),c(1),c64(0)),n(:drop),
            n(:local_set,'value'),n(:if, bodies:[[n(:unreachable)]]),ret(get('value'))]
    # Proc returns (status,value,target); the status is the sole stack item left for if.
    function('alias_invoke',[['proc','i32'],['value','i64']],['i64'],[['argv','i32']],body,['alias_invoke'])
  end

  def compile(gen)
    owner = @name.split('#').first
    instances = @s.fetch('objects').select { |o| o['kind'] == 'Instance' && o['class'] == owner }
    raise 'unique saved receiver required' unless instances.one?
    obj = instances.first
    by_id = @s.fetch('objects').to_h { |o| [o.fetch('id'), o] }
    self_at = gen.instance_variable_get(:@restored).offsets.fetch(obj.fetch('id'))
    fields = gen.instance_variable_get(:@runtime_layouts).fetch(obj['id']).fetch('fields')
    records = @s.fetch('ireps')
    method = records.fetch(@s.fetch('methods').fetch(@name))
    insns = method.fetch('instructions')
    raise 'expected one required integer' unless insns.first.values_at('op','args') == ['ENTER',[262144]]
    raise 'unsupported exception handlers' unless Array(method['catch_handlers']).empty?
    vars = {1=>:integer}
    code = ['(local.set $r1 (i64.or (i64.shl (i64.extend_i32_s (local.get $value)) (i64.const 3)) (i64.const 1)))']
    result = nil
    insns.drop(1).each_with_index do |ins, index|
      a,b,count = ins.fetch('args')
      case ins.fetch('op')
      when 'GETIV'
        key = method.fetch('symbols').fetch(b)
        vars[a] = by_id.fetch(obj.fetch('ivars').fetch(key).fetch('ref'))
        offset = fields.fetch(key).fetch('value_offset')
        code << "(local.set $r#{a} (i64.load offset=#{offset} (i32.add (global.get $base) (i32.const #{self_at}))))"
      when 'MOVE'
        vars[a] = vars.fetch(b)
        code << "(local.set $r#{a} (local.get $r#{b}))"
      when 'SEND', 'SEND0'
        raise 'expected Proc#call' unless method.fetch('symbols').fetch(b) == 'call' && vars.fetch(a).fetch('kind') == 'Closure'
        closure = vars.fetch(a)
        if ins.fetch('op') == 'SEND'
          raise 'expected a single integer argument' unless count == 1 && vars.fetch(a+1) == :integer
          code << "(local.set $r#{a} (call $invoke (i32.wrap_i64 (local.get $r#{a})) (local.get $r#{a+1})))"
          vars[a] = :guest_value
        else
          ops = records.fetch(closure.fetch('irep')).fetch('instructions')
          get = ops.fetch(1)
          raise 'unsupported reader Proc' unless ops.map { |i| i['op'] } == %w[ENTER GETUPVAR RETURN] &&
            ops.first['args'] == [0] && get['args'][2].zero? && ops.last['args'] == [get['args'][0]]
          slot = get['args'][1]
          env = by_id.fetch(closure.fetch('env').fetch('ref'))
          cell = by_id.fetch(env.fetch('cells').to_h.fetch(slot).fetch('ref'))
          vars[a] = by_id.fetch(cell.fetch('value').fetch('ref'))
          code << "(local.set $r#{a} (call $captured (local.get $r#{a}) (i32.const #{slot})))"
        end
      when 'ARRAY'
        raise 'expected terminal pair of arrays' unless b == 2 && index == insns.length-3 &&
          [vars[a],vars[a+1]].all? { |o| o.is_a?(Hash) && o['kind'] == 'Array' }
        result = a
      when 'RETURN'
        raise 'expected terminal return' unless a == result && index == insns.length-2
        code << "(local.get $r#{a}) (local.get $r#{a+1})"
      else raise "unsupported alias entry instruction #{ins['op']}"
      end
    end
    raise 'missing pair' unless result
    locals = (0...method.fetch('nregs')).map { |r| "(local $r#{r} i64)" }.join(' ')
    <<~WAT
      (module
       (import "request" "memory" (memory 1 1024))
       (import "image" "base" (global $base i32))
       (import "image" "invoke" (func $invoke (param i32 i64) (result i64)))
       (func $address (param $p i64) (result i32) (i32.add (global.get $base) (i32.wrap_i64 (local.get $p))))
       (func $captured (param $proc i64) (param $slot i32) (result i64) (local $env i32) (local $i i32) (local $entry i32)
        (local.set $env (call $address (i64.load offset=48 (call $address (local.get $proc)))))
        (loop $scan
         (if (i32.ge_u (local.get $i) (i32.load offset=44 (local.get $env))) (then unreachable))
         (local.set $entry (i32.add (local.get $env) (i32.shl (local.get $i) (i32.const 4))))
         (if (i32.eq (i32.load offset=48 (local.get $entry)) (local.get $slot))
           (then (return (i64.load offset=32 (call $address (i64.load offset=56 (local.get $entry)))))))
         (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $scan)) unreachable)
       (func (export "exercise") (param $value i32) (result i64 i64) #{locals} #{code.join("\n")})
       (func (export "length") (param $ref i64) (result i32) (i32.load offset=32 (call $address (local.get $ref))))
       (func $payload (export "payload") (param $ref i64) (result i32)
         (i32.add (global.get $base) (i32.load offset=40 (call $address (local.get $ref)))))
       (func (export "at") (param $ref i64) (param $i i32) (result i64)
         (if (i32.ge_u (local.get $i) (i32.load offset=32 (call $address (local.get $ref)))) (then unreachable))
         (i64.shr_s (i64.load (i32.add (call $payload (local.get $ref)) (i32.shl (local.get $i) (i32.const 3)))) (i64.const 3))))
    WAT
  end
end

prepared, core_file, out, name = ARGV
FileUtils.mkdir_p(out)
bytes = File.binread(prepared)
snapshot = JSON.parse(bytes, max_nesting:false).fetch('snapshot')
entry = AliasEntry.new(snapshot,name)
extension = Module.new do
  define_method(:assemble) do |gen|
    full = super(gen)
    File.write(File.join(out,'array-aot.wat'),entry.compile(gen))
    ChiburuPrototype::ModuleIR::Assembly.new(full.fields + [entry.vm_adapter])
  end
end
ChiburuWIT.singleton_class.prepend(extension)
core = ChiburuPrototype::RubyIR::CoreBuildArtifact
store = core::Store.new(JSON.parse(File.binread(core_file)), mrbc:ENV.fetch('MRBC'))
program = ChiburuPrototype::RubyIR::Program.new(snapshot)
emission, = core.within(store) {ChiburuWIT.compile_prepared(program,release:false)}
File.write(File.join(out,'array-vm.wat'),ChiburuRelativeVMImage.link(emission.to_s,Digest::SHA256.hexdigest(bytes)))
