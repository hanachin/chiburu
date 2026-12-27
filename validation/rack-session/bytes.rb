# frozen_string_literal: true

class ByteEditor
  def edit(input, mask)
    output = input.dup
    i = 0
    while i < mask.bytesize
      output.setbyte(i, output.getbyte(i) ^ mask.getbyte(i))
      i += 1
    end
    output
  end

  def call(env)
    input = env.fetch("PATH_INFO")
    mask = env.fetch("QUERY_STRING")
    [200, {}, [input, edit(input, mask), input]]
  end
end

Chiburu.run ByteEditor.new
