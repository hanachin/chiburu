# Adapted from mruby 4.0.0 mruby-proc-ext (MIT; see notices).
# Internal IREPs: curry 228..231, compose-left 232..233, right 234..235.
def __proc_curry(arity=self.arity)
  type = :proc
  abs = lambda { |a| a < 0 ? -a - 1 : a }
  arity = abs[arity]
  if lambda?
    type = :lambda
    own = self.arity
    if (own >= 0 && arity != own) || (own < 0 && abs[own] > arity)
      raise ArgumentError
    end
  end
  target = self
  make_curry = proc do |given=[]|
    __send__(type) do |*args|
      collected = given + args
      if collected.size >= arity
        target[*collected]
      else
        make_curry[collected]
      end
    end
  end
  make_curry.call
end

def __proc_compose_left(other)
  ->(*args, **opts, &block) { call(other.call(*args, **opts, &block)) }
end

def __proc_compose_right(other)
  ->(*args, **opts, &block) { other.call(call(*args, **opts, &block)) }
end
