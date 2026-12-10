# frozen_string_literal: true

require 'json'

def escaped_block(value, cleaned)
  proc do
    begin
      break value
    ensure
      cleaned[0] += 1
    end
  end
end

def invoke_missing_block
  yield
end

# Exercise Ruby's argument binder for the finite fixture signatures. The
# expressions interpolated below come only from these fixed parameter names.
def bind_arguments(input)
  params, slots = [], []
  if input.fetch('req') == 1
    params << 'first'
    slots << 'first'
  end
  if input.fetch('opt') == 1
    params << 'optional = :absent'
    slots << 'optional == :absent ? nil : optional'
  end
  params << '*rest' if input.fetch('rest')
  if input.fetch('post') == 1
    params << 'last'
    slots << 'last'
  end
  params << '**keywords'
  form = input.fetch('strict') ? 'lambda' : 'proc'
  rest = input.fetch('rest') ? 'rest' : '[]'
  supplied = input.fetch('opt') == 1 ? 'optional == :absent ? 0 : 1' : '0'
  signature = "#{form} { |#{params.join(', ')}| [[#{slots.join(', ')}], #{rest}, (#{supplied}), keywords] }"
  block = eval(signature, binding, __FILE__, __LINE__)
  args = Array.new(input.fetch('n')) { |i| 11 + i }
  bound, rest_values, supplied_count, keys = block.call(*args, **{x: 1}.merge(x: 2, y: 3))
  {refused: false, bound: bound, restValues: rest_values, supplied: supplied_count,
   keys: keys.map { |key, value| {key: key.to_s, value: value} }}
rescue ArgumentError
  {refused: true, bound: [], restValues: [], supplied: 0, keys: []}
end

rows = JSON.parse(STDIN.read).to_h do |row|
  input = row.fetch('input')
  observed =
    if row.fetch('family') == 'arguments'
      bind_arguments(input)
    elsif row.fetch('family') == 'block_completion'
      cleaned = [0]
      value = input['value']
      value = [value.fetch('bytes')].pack('H*') if value.is_a?(Hash)
      begin
        result = escaped_block(value, cleaned).call
        {mode: 'return', target: '', result: result, cleaned: cleaned.first}
      rescue LocalJumpError => error
        {mode: 'raise', target: '', result: error.class.name, cleaned: cleaned.first}
      end
    else
      begin
        {mode: 'return', result: invoke_missing_block}
      rescue LocalJumpError => error
        {mode: 'raise', result: error.class.name}
      end
    end
  [row.fetch('id'), observed]
end
puts JSON.generate(rows)
