class Branches
  CODES = [201, 202, 203, 204]
  def call(env)
    path = env['PATH_INFO']
    status = 200
    if path.include?('a')
      first = CODES
      status = first[0]
    end
    if path.include?('b')
      second = CODES
      status = second[1]
    end
    if path.include?('c')
      third = CODES
      status = third[2]
    end
    if path.include?('d')
      fourth = CODES
      status = fourth[3]
    end
    [status, {}, [path]]
  end
end
Chiburu.run Branches.new
