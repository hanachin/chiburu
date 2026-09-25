module Host; end
r = /あ(😀)(x)?()/
m = r.match('前あ😀後')
raise 'capture' unless m[0] == 'あ😀' && m[1] == '😀' && m[2].nil? && m[3] == ''
raise 'byteoffset' unless m.byteoffset(0) == [3, 10]
raise 'pre' unless m.pre_match == '前'
raise 'post' unless m.post_match == '後'
raise 'no match' unless r.match('no').nil?
Host.write('test://result', [m[0], m.byteoffset(0), m.pre_match, m.post_match])
