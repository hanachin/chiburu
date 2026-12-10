class ReturningOperations
  def self.with_response
    yield
  end

  def self.call(env)
    with_response do
      path = env['PATH_INFO']
      if path == '/health'
        [200, {}, ['healthy']]
      elsif path.nil?
        [400, {}, ['missing']]
      else
        Host::Stdio.write('before')
        begin
          label = if env['HTTP_X_UTF8'] == 'yes'
            path.dup.force_encoding('UTF-8').swapcase
          else
            path.swapcase
          end
          [200, {}, [label]]
        rescue ArgumentError => error
          Host::Stdio.write('rescued')
          [422, {}, [error.message]]
        ensure
          Host::Stdio.write('after')
        end
      end
    end
  end
end

Chiburu.run(ReturningOperations)
