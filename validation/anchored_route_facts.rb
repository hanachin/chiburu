class RouteFact
  def call(env)
    path = env['PATH_INFO'] || ''
    if /\A(?-mix:\/posts)\Z/.match(path)
      return [500, {}, ['overlap']] if /\A\/users\/(?<id>[^\/]+)\z/.match(path)
      return [200, {}, ['posts']]
    end
    matched = /\A\/users\/(?<id>[^\/]+)\z/.match(path)
    return [404, {}, ['missing']] unless matched
    [200, {}, [matched[1]]]
  end
end
Chiburu.run RouteFact.new
