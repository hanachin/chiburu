import assert from "node:assert/strict";
import {spawnSync} from "node:child_process";
import {createQueryService} from "../../compiler/ruby/host/query-service.mjs";

const cases = [];
function add(input, encoding = 0, bytes = 4194304, params = 4096) {
  cases.push([Buffer.from(input).toString("hex"), encoding, bytes, params]);
}
for (const input of [
  "", "q=", "q=first&q=last", "q=%ZZ", "title=first&title=後の題名", "items[][name]=Ruby&items[][name]=Rack", "a&a=",
  "   a=+%E6%97%A5=%2b&  b=x+z&&", "& &", "&a&&b&", "=x&=", "a=1&b=%ZZ&c=3",
  "%F=1", "%FF=1&a=%00", "a=%FF", "a=%25ZZ", "a=%ZZ=3", "a=b=c",
]) {
  add(input);
  add(input, 0, 4194304, 0);
  add(input, 0, 4194304, 2);
}
add("body=" + "%E6%B2%96".repeat(2600) + "&title=last");
add("bad=%ZZ" + "&".repeat(4096));
for (const encoding of [0, 4, 8]) {
  add([97, 61, 255], encoding);
  add([97, 61, 37, 255, 87], encoding);
  add("é=+", encoding);
  add("a=%ZZ&b=0", encoding, 6, 1);
}
let random = 1;
for (let sample = 0; sample < 512; sample++) {
  const alphabet = [0, 32, 37, 38, 43, 48, 50, 52, 61, 65, 91, 93, 97, 122, 194, 255];
  const input = [];
  for (let i = 0; i < sample % 37; i++) {
    random = (Math.imul(random, 1664525) + 1013904223) >>> 0;
    input.push(alphabet[(random >>> 16) % alphabet.length]);
  }
  add(input, [0, 4, 8][sample % 3], sample % 13 === 0 ? 19 : 4096, 1 + sample % 7);
}

const ruby = spawnSync(process.env.RUBY ?? "ruby", ["-rbundler/setup", "-r", "rack", "-r", "json", "-e", `
  modes = {0 => Encoding::UTF_8, 4 => Encoding::BINARY, 8 => Encoding::US_ASCII}
  results = JSON.parse(STDIN.read).map do |hex, mode, bytesize, count|
    parser = Rack::QueryParser.new(Rack::QueryParser::Params, 32, bytesize_limit: bytesize, params_limit: count)
    input = [hex].pack("H*").force_encoding(modes.fetch(mode))
    pairs = []
    invalid = nil
    limit = nil
    begin
      parser.send(:each_query_pair, input, "&") do |key, value|
        raise "decoded key encoding changed" if key.encoding != Encoding::UTF_8
        raise "decoded value encoding changed" if value && value.encoding != Encoding::UTF_8
        pairs << [key.unpack1("H*"), value&.unpack1("H*")]
      end
    rescue Rack::QueryParser::InvalidParameterError => error
      invalid = error.message.unpack1("H*")
    rescue Rack::QueryParser::QueryLimitError => error
      limit = error.message
    end
    limit ? {err: limit} : {ok: {pairs: pairs, invalid: invalid}}
  end
  puts JSON.generate(results)
`], {input: JSON.stringify(cases), encoding: "utf8", maxBuffer: 4 << 20});
assert.equal(ruby.status, 0, ruby.stderr);

const service = createQueryService();
const hex = value => Buffer.from(value).toString("hex");
const expected = JSON.parse(ruby.stdout);
for (const [index, [input, encoding, bytes, params]] of cases.entries()) {
  const result = service.parse(Buffer.from(input, "hex"), encoding, bytes, params);
  const actual = result.err ? result : {ok: {
    pairs: result.ok.pairs.map(([key, value]) => [hex(key), value === null ? null : hex(value)]),
    invalid: result.ok.invalid === null ? null : hex(result.ok.invalid),
  }};
  assert.deepEqual(actual, expected[index], JSON.stringify(cases[index]));
}
console.log(`${cases.length} query inputs matched Rack's ordered pairs and error messages`);
