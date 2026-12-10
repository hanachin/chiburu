# frozen_string_literal: true
require 'json'
require 'digest'
source_root = ENV.fetch('CHIBURU_SOURCE', File.expand_path('../../compiler/ruby', __dir__))
require File.join(source_root, 'host/compiler_entry')

class CaptureAdapter
  include ChiburuWIT::WireIR

  def initialize(plan, token, snapshot)
    @plan, @token, @snapshot = plan, token, snapshot
  end

  def op(id, *values) = n(id, children: values)
  def store32(ptr, offset, value) = n(:i32_store, offset, 4, children: [ptr, value])
  def store64(ptr, offset, value) = n(:i64_store, offset, 8, children: [ptr, value])
  def i32s(*names) = names.map { |name| [name, 'i32'] }

  def exported(name, params, results, locals, body)
    function(name, params, results, locals, body, [name])
  end

  def fields(gen)
    fields = [exported('capture_id', [], ['i32'] * 4, [], [ret(*@token.map { |word| c(word) })])]
    @plan.fetch('methods').each_with_index do |method, index|
      owner = method.fetch('entry').split('#').first
      receivers = @snapshot.fetch('objects').select { |o| o['kind'] == 'Instance' && o['class'] == owner }
      raise 'ambiguous receiver' unless receivers.size == 1
      receiver = gen.instance_variable_get(:@restored).offsets.fetch(receivers.first.fetch('id'))
      fields.concat(entry(method, index, receiver))
    end
    fields
  end

  def entry(method, index, receiver)
    slots = method.fetch('slots')
    children = method.fetch('closures')
    rid = method.fetch('irep')
    raise 'method mismatch' unless @snapshot.fetch('methods').fetch(method.fetch('entry')) == rid
    records = @snapshot.fetch('ireps')
    record = records.find { |row| row.fetch('id') == rid }
    raise 'child mismatch' unless record.fetch('children') == children.map { |child| child.fetch('irep') }

    ctx, env, cell, proc = %w[ctx env cell proc].map { |id| get(id) }
    open = [
      set('ctx', call('alloc', c(8 + 4 * children.size))),
      set('env', call('alloc', c(48 + 16 * slots.size))),
      call('init_header', env, c(9), c(16 + 16 * slots.size)),
      store32(env, 4, c(1)), store64(env, 32, c64(0)), store32(env, 40, c(rid)),
      store32(env, 44, c(slots.size)), store32(ctx, 0, env), store32(ctx, 4, c(index))
    ]
    slots.each_with_index do |slot, pos|
      at = 48 + 16 * pos
      open.concat([set('cell', call('alloc', c(40))), call('init_header', cell, c(8), c(8)),
                   store64(cell, 32, c64(0)), store32(env, at, c(slot)), store32(env, at + 4, c(0)),
                   store64(env, at + 8, op(:i64_extend_i32_u, cell))])
    end
    children.each_with_index do |child, site|
      code = c(child.fetch('irep'))
      open.concat([call('vm_object_record_nesting', code, n(:global_get, 'vm_object_nesting')),
                   set('proc', op(:i32_wrap_i64, call('vm_closure', code, c64(receiver), env))),
                   store32(proc, 36, c(1)), store32(ctx, 8 + 4 * site, proc)])
    end
    open << ret(ctx)

    guard_ctx = branch(op(:i32_ne, load(ctx, 4), c(index)), [n(:unreachable)])
    slot = get('slot')
    raw = get('value')
    encoded = op(:i64_or, op(:i64_shl, raw, c64(3)), c64(1))
    from_env = call('vm_upvar', load(ctx), slot, c(0))
    unpack = ->(v) { op(:i64_shr_s, v, c64(3)) }
    put = [guard_ctx, branch(op(:i64_ne, raw, unpack.call(encoded)), [n(:unreachable)]),
           call('vm_set_upvar', load(ctx), slot, c(0), encoded)]
    read = [guard_ctx, set('value', from_env), branch(op(:i64_ne, op(:i64_and, raw, c64(7)), c64(1)), [n(:unreachable)]),
            ret(unpack.call(raw))]
    site = get('site')
    invoke = [guard_ctx, branch(op(:i32_ge_u, site, c(children.size)), [n(:unreachable)]),
              call('vm_proc_call', load(op(:i32_add, ctx, op(:i32_mul, site, c(4))), 8), c(0), c(0), c64(0)),
              n(:drop), n(:drop)]
    [exported("open_#{index}", [], ['i32'], i32s('ctx','env','cell','proc'), open),
     exported("put_#{index}", i32s('ctx','slot') + [['value','i64']], [], [], put),
     exported("get_#{index}", i32s('ctx','slot'), ['i64'], [['value','i64']], read),
     exported("invoke_#{index}", i32s('ctx','site'), ['i32'], [], invoke)]
  end
end

prepared_path, core_path, dir, mode = ARGV
raise 'unknown build mode' unless [nil, 'shared'].include?(mode)
image_base = mode == 'shared' ? 65_536 : 0
data = File.binread(prepared_path)
plan_bytes = File.binread(File.join(dir, 'plan.json'))
plan = JSON.parse(plan_bytes)
abort 'prepared input mismatch' unless plan.fetch('prepared_sha256') == Digest::SHA256.hexdigest(data)
abort 'AOT input mismatch' unless plan.fetch('aot_sha256') == Digest::SHA256.file(File.join(dir, 'caller.wasm')).hexdigest
snapshot = JSON.parse(data, max_nesting: false).fetch('snapshot')
adapter = CaptureAdapter.new(plan, Digest::SHA256.digest(plan_bytes).unpack('N4'), snapshot)
extension = Module.new do
  define_method(:assemble) do |gen|
    base = super(gen)
    if image_base.positive?
      base.fields.each do |field|
        if field.style == :data && field.value.address < image_base
          raise "VM data overlaps AOT memory at #{field.value.address}"
        end
      end
    end
    ChiburuPrototype::ModuleIR::Assembly.new(base.fields + adapter.fields(gen))
  end
end
ChiburuWIT.singleton_class.prepend(extension)
program = ChiburuPrototype::RubyIR::Program.new(snapshot)
core = ChiburuPrototype::RubyIR::CoreBuildArtifact
store = core::Store.new(JSON.parse(File.binread(core_path)), mrbc: ENV.fetch('MRBC'))
emission, = core.within(store) { ChiburuWIT.compile_prepared(program, release: false, image_base: image_base) }
File.write(File.join(dir, mode == 'shared' ? 'shared-image.wat' : 'full.wat'), emission.to_s)
