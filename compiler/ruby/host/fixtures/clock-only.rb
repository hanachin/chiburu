require_relative '../generated/clock'
class ClockOnlyApplication
  def call(_env)
    [200, {'content-type'=>'text/plain'}, [Host::Clock.now.to_s]]
  end
end
Chiburu.run(ClockOnlyApplication.new)
