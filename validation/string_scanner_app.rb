require 'strscan'

class ScannerPorts
  def call(env)
    input = env['PATH_INFO'].to_s
    case env['QUERY_STRING']
    when 'header'
      scanner = StringScanner.new(input.b)
      prefix = scanner.skip(/multipart\/[!#$%&'*+\-.^_`|~0-9A-Za-z]+/ni)
      scanner.skip(/[ \t]*/n)
      scanner.skip(/;/n)
      scanner.skip(/[ \t]*/n)
      key = scanner.scan(/[!#$%&'*+\-.^_`|~0-9A-Za-z]+/n)
      boundary = key && key.casecmp?('boundary')
      size = scanner.match?(/\s+=/n)
      scanner.skip(/=/n)
      value = scanner.scan(/"((?:[\t \x21\x23-\x5B\x5D-\x7E\x80-\xFF]|\\[\t \x21-\x7E\x80-\xFF])*)"/n)
      capture = scanner[1]
      [200, {}, [prefix.to_s, '|', key.to_s, '|', boundary.to_s, '|', size.to_s, '|', value.to_s, '|', capture.to_s, '|', scanner.pos.to_s]]
    when 'cursor'
      scanner = StringScanner.new(input.dup.force_encoding(Encoding::UTF_8))
      other = StringScanner.new("xy")
      first = scanner.getch
      look = scanner.peek(2)
      found = scanner.scan_until(/([A-Z]+)([0-9]+)?/)
      before = scanner.pos
      last = scanner[-1]
      present = scanner.matched?
      scanner.check(/Q/)
      [200, {}, [first.to_s, '|', look, '|', found.to_s, '|', last.to_s, '|', before.to_s, '|',
                 present.to_s, '|', scanner.matched?.to_s, '|', other.pos.to_s, '|', scanner.eos?.to_s]]
    when 'literal'
      text = 'x'.b.dup
      scanner = StringScanner.new(text)
      scanner.concat(input.b)
      first = scanner.scan_full('x', false, true)
      where = scanner.search_full('A', true, false)
      [200, {}, [text, '|', first.to_s, '|', where.to_s, '|', scanner.matched.to_s,
                 '|', scanner.terminate.pos.to_s, '|', scanner.rest_size.to_s]]
    when 'replace'
      source = 'abc'.dup
      scanner = StringScanner.new(source)
      scanner.scan(/(a)/)
      source.replace('XYZ')
      capture = scanner[1]
      scanner.string = input.b
      scanner.get_byte
      scanner.pos = -1
      scanner.check(/(Z)/)
      [200, {}, [capture.to_s, '|', scanner.matched_size.to_s, '|', scanner.size.to_s, '|',
                 scanner.rest, '|', scanner.rest_size.to_s, '|', scanner.pre_match.to_s, '|', scanner.post_match.to_s]]
    when 'invalid'
      source = 'x'.dup
      scanner = StringScanner.new(source)
      scanner.scan(/x/)
      source.replace(input.dup.force_encoding(Encoding::UTF_8))
      begin
        scanner.check(/Q/)
      rescue ArgumentError
        return [200, {}, [scanner.matched?.to_s, '|', scanner.pos.to_s]]
      end
      [200, {}, [scanner.matched?.to_s, '|', scanner.pos.to_s, '|', scanner.respond_to?(:skip).to_s]]
    else
      scanner = StringScanner.new(input.b, fixed_anchor: true)
      scanner.get_byte
      hit = scanner.match?(/\AA/)
      scanner.reset
      at_start = scanner.check(/\AA/)
      [200, {}, [hit.to_s, '|', at_start.to_s, '|', scanner.pos.to_s, '|', scanner.fixed_anchor?.to_s]]
    end
  rescue ArgumentError, RangeError => error
    [200, {}, [error.message]]
  end
end
Chiburu.run ScannerPorts.new
