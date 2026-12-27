# frozen_string_literal: true

class RequestGuard
  def match?(env, value)
    return false if value.empty?
    raise ArgumentError, 'first' if value == 'bad'
    raise KeyError, 'second' if value == 'missing'
    return true if value == 'allow'

    value == env['PATH_INFO']
  end

  # A rescued error skips the fallback, unlike an ordinary false return.
  def allowed?(env, value)
    match?(env, value) || !value.empty?
  rescue StandardError
    false
  end

  def detail(env, value)
    match?(env, value) ? 'matched' : 'other'
  rescue StandardError => error
    error.message
  ensure
    env['finished'] = 'yes'
  end

  def label(value)
    text = 'query=' + value
    text << '!' unless value.empty?
    text
  end

  def reject(env)
    env['result'] = 'rejected'
  end

  def call(env)
    value = env.fetch('QUERY_STRING')
    env['result'] = 'allowed'
    reject(env) unless allowed?(env, value)
    [200, {}, [label(value), '/', env.fetch('result'), '/', detail(env, value), '/', env.fetch('finished')]]
  end
end

Chiburu.run RequestGuard.new
