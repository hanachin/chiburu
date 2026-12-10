require 'json'
module Chiburu
  class << self
    attr_reader :app
    def run(app)
      @app = app
    end
  end
end

fixtures = %w[upcase to_s].map do |name|
  {'name'=>name,'env'=>{'PATH_INFO'=>'/Ada','HTTP_X_METHOD'=>name}}
end
cases, output, entry = ARGV
rows = fixtures.map do |test|
  load entry
  status, headers, body = Chiburu.app.call(test.fetch('env'))
  {'name'=>test.fetch('name'),'status'=>status,'headers'=>headers,'body_hex'=>body.join.unpack1('H*'),'logs'=>''}
end
File.write(cases, JSON.generate(fixtures))
File.write(output, JSON.generate('ruby'=>RUBY_DESCRIPTION,'rows'=>rows))
