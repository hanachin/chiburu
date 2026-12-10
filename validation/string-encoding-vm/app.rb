class StringEncodingProbe
  def call(env)
    input=env['VALUE'].dup.force_encoding(env['VALUE_MODE'])
    from=env['FROM'].dup.force_encoding(env['FROM_MODE'])
    to=env['TO'].dup.force_encoding(env['TO_MODE'])
    input.freeze if env['FROZEN']=='yes'
    begin
      value=case env['PATH_INFO']
      when '/squeeze' then input.squeeze
      when '/squeeze-set' then input.squeeze(from)
      when '/squeeze-sets' then input.squeeze(from,to)
      when '/squeeze!' then input.squeeze!
      when '/delete' then input.delete(from)
      when '/delete!' then input.delete!(from)
      when '/tr' then input.tr(from,to)
      when '/tr_s' then input.tr_s(from,to)
      when '/tr!' then input.tr!(from,to)
      when '/tr_s!' then input.tr_s!(from,to)
      end
      outcome=value.nil? ? 'nil' : (value.equal?(input) ? 'self' : 'new')
      value=input if value.nil?
      [200,{'encoding'=>value.encoding.name,'result'=>outcome},[value]]
    rescue ArgumentError, EncodingError, FrozenError => error
      [422,{'encoding'=>input.encoding.name,'result'=>error.class.to_s},[input]]
    end
  end
end
Chiburu.run(StringEncodingProbe.new)
