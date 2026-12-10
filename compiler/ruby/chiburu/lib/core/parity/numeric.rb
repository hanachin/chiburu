module Math
  class DomainError < ArgumentError; end
end
# Numeric algorithms shared by the initialization and execution VMs.
class Numeric
  include Comparable
  def zero?; self == 0; end
  def nonzero?; zero? ? nil : self; end
  def positive?; self > 0; end
  def negative?; self < 0; end
  def div(other); (self / other).floor; end
  def fdiv(other); to_f / other; end
  def quo(other); to_f / other; end
  def ceildiv(other); -(self.div(-other)); end
  def divmod(other); n=div(other); [n,self-n*other]; end
  def modulo(other); self % other; end
  def remainder(other)
    value=self % other
    if value != 0 && ((self < 0 && other > 0) || (self > 0 && other < 0))
      value-other
    else
      value
    end
  end
  def step(limit=nil,increment=1)
    raise ArgumentError, "step can't be 0" if increment == 0
    return to_enum(:step,limit,increment) unless __core_block_given
    floating=__core_type(Float) || increment.__core_type(Float) || limit.__core_type(Float)
    value=floating ? to_f : self
    # A finite increment cannot traverse a range with identical infinite ends.
    return self if value.__core_type(Float) && value.infinite? && limit==value && (!increment.__core_type(Float) || increment.finite?)
    if floating && (increment.__core_type(Float) && increment.infinite?)
      if limit.__core_nil || (increment > 0 ? value <= limit : value >= limit)
        yield value
      end
      return self
    end
    if increment > 0
      while limit.__core_nil || value <= limit
        yield value; value += increment
      end
    else
      while limit.__core_nil || value >= limit
        yield value; value += increment
      end
    end
    self
  end
end
class Integer
  # Integer.sqrt is part of the Integer class API (not an instance method).
  # Newton iteration stays in Integer arithmetic, so it is exact for bignums
  # and does not depend on Float precision.
  def self.sqrt(value)
    n = value.__to_int
    raise Math::DomainError, 'Numerical argument is out of domain' if n < 0
    return n if n < 2
    x = n / 2 + 1
    y = (x + n / x) / 2
    while y < x
      x = y
      y = (x + n / x) / 2
    end
    x
  end

  def succ; self+1; end
  alias next succ
  def pred; self-1; end
  def even?; (self & 1) == 0; end
  def odd?; (self & 1) == 1; end
  def integer?; true; end
  def finite?; true; end
  def infinite?; nil; end
  def times(&block)
    return to_enum(:times) unless block
    i=0;while i<self;block.call(i);i+=1;end;self
  end
  def upto(limit,&block)
    return to_enum(:upto,limit) unless block
    i=self;while i<=limit;block.call(i);i+=1;end;self
  end
  def downto(limit,&block)
    return to_enum(:downto,limit) unless block
    i=self;while i>=limit;block.call(i);i-=1;end;self
  end
  def gcd(other)
    other=other.to_int
    a=abs;b=other.abs
    while b != 0;a,b=b,a%b;end;a
  end
  def lcm(other)
    other=other.to_int
    return 0 if self==0 || other==0
    ((self/gcd(other))*other).abs
  end
  def gcdlcm(other); [gcd(other),lcm(other)]; end
  def bit_length
    n=self<0 ? ~self : self
    bits=0;while n>0;n >>= 1;bits+=1;end;bits
  end
  def digits(base=10)
    base=base.to_int
    raise ArgumentError,'invalid radix' if base<2
    raise Math::DomainError,'out of domain' if self<0
    return [0] if self==0
    n=self;out=[];while n>0;out << n%base;n /= base;end;out
  end
  def pow(exponent,modulus=nil)
    exponent=exponent.to_int
    return self ** exponent if modulus.__core_nil
    modulus=modulus.to_int
    raise RangeError,'negative exponent' if exponent<0
    raise ZeroDivisionError,'divided by 0' if modulus==0
    result=1;base=self%modulus
    while exponent>0
      result=(result*base)%modulus if exponent.odd?
      exponent >>= 1;base=(base*base)%modulus if exponent>0
    end
    result%modulus
  end
end
class Float
  def integer?; false; end

end
