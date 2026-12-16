# Several generated functions share the same required input. Its byte length
# also flows to a header. Only the response body needs the concatenated text.
class ReferenceOutput
  def call(env)
    text = env["QUERY_STRING"].dup.force_encoding(Encoding::UTF_8)
    result = "<ul>"
    16.times do
      result = result + "<li>" + text + ":" + text + "</li>"
    end
    result = result + "</ul>"
    [200, {"content-length" => result.bytesize.to_s}, [result]]
  end
end

Chiburu.run(ReferenceOutput.new)
