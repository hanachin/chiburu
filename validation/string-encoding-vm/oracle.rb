require 'json'

module Chiburu
  def self.run(app)
    cases=[]
    record = lambda do |hex, mode, from, from_mode, to, to_mode, method, frozen|
      env={'PATH_INFO'=>'/'+method,'VALUE'=>[hex].pack('H*'),'VALUE_MODE'=>mode,
           'FROM'=>[from].pack('H*'),'FROM_MODE'=>from_mode,'TO'=>[to].pack('H*'),'TO_MODE'=>to_mode}
      env['FROZEN']='yes' if frozen
      status,headers,body=app.call(env)
      cases << {request:env.transform_values{|value|value.unpack1('H*')},status:status,headers:headers,hex:body.join.unpack1('H*')}
    end
    bin='ASCII-8BIT'; utf='UTF-8'; ascii='US-ASCII'
    samples=[
      [(0..255).flat_map{|byte|[byte,byte]}.pack('C*').unpack1('H*'),bin,'80',bin,'ff',bin],
      ['f09f8cbaf09f8cba',utf,'f09f8cba',utf,'f09f8cb1',utf],
      ['65cc81cc81',utf,'cc81',utf,'cc80',utf],
      ['e38182e38182',utf,'5e61',utf,'78',utf],
      ['6162',utf,'5e61',utf,'e38182',utf],
      ['ffff6100',bin,'ff',bin,'80',bin],
      ['8080618061',bin,'61',utf,'ff',bin],
      ['000061',bin,'00',ascii,'00',ascii],
      ['c3a9c3a9',bin,'c3',bin,'ff',bin],
      ['e38182e38182e38184',utf,'e38182',utf,'e38186',utf],
      ['6161',bin,'61',utf,'e38182',utf],
      ['6161',utf,'61',ascii,'ff',bin],
      ['414142',ascii,'412d42',ascii,'61',utf],
      ['414142',ascii,'5e42',ascii,'5e61',ascii],
      ['6161',utf,'6161',utf,'6263',utf],
      ['6161',ascii,'61',utf,'',bin],
      ['',bin,'61',utf,'ff',bin],
      ['ff',bin,'e38182',utf,'61',utf],
      ['6161c3',utf,'61',ascii,'62',ascii],
      ['8080',ascii,'61',ascii,'62',ascii],
      ['61',utf,'c3',utf,'62',utf],
      ['61',utf,'61',utf,'ff',utf],
      ['6161',bin,'61',bin,'61',bin],
      ['7a',utf,'61',utf,'ff',bin],
      ['c3a9c3a9',utf,'c3a9',utf,'c3a9',utf],
    ]
    methods=%w[squeeze squeeze-set squeeze-sets squeeze! delete delete! tr tr_s tr! tr_s!]
    samples.each do |sample|
      methods.each{|method|record.call(*sample,method,false)}
    end

    # Repeatable cross-product sample, including malformed input and frozen receivers.
    rng=Random.new(42)
    pool=%w[00 0021 61 6161 ff a0 c3a9 e38182 612d63 5e61 5c61 5e 6161ff eda080]
    pool.unshift('')
    modes=[utf,ascii,bin]
    1800.times do
      hex,from,to=3.times.map{pool.sample(random:rng)}
      mode,from_mode,to_mode=3.times.map{modes.sample(random:rng)}
      record.call(hex,mode,from,from_mode,to,to_mode,methods.sample(random:rng),rng.rand(10)==0)
    end
    puts JSON.generate(cases)
  end
end
require_relative 'app'
