# frozen_string_literal: true

class BinaryRecord
  def fields(data)
    return "short" if data.bytesize <= 3
    tail = data.slice!(3..-1)
    field = data.slice!(1, 2)
    [data, field, tail].join("/")
  end

  def call(env)
    input = env["QUERY_STRING"].to_s.b.force_encoding(Encoding::UTF_8)
    # A byte count cannot guarantee a UTF-8 character index is in range.
    fourth = input.bytesize > 3 ? input[3..-1] : nil
    suffix = input.slice!(1..-1)
    data = env.fetch("PATH_INFO").b
    parts = fields(data.dup)
    prefix = data.slice!(0, 1)
    count, = data.unpack("v")
    number = begin
      (2 + count).to_s
    rescue TypeError
      "short"
    end
    [200, {}, [input, "|", suffix.to_s, "|", prefix, "|", number, "|", parts, "|", fourth || "absent"]]
  end
end

Chiburu.run BinaryRecord.new
