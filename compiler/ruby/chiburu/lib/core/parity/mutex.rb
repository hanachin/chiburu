# frozen_string_literal: true
# Single-thread Mutex facade. State and primitive operations are VM-native;
# synchronize is Ruby so normal ensure/control-flow unwinding releases the lock.
class Mutex
  def lock; __core_mutex_lock; end
  def unlock; __core_mutex_unlock; end
  def try_lock; __core_mutex_try_lock; end
  def locked?; __core_mutex_locked; end
  def owned?; __core_mutex_owned; end

  def synchronize
    raise ThreadError, 'must be called with a block' unless __core_block_given
    __core_mutex_lock
    begin
      __core_mutex_validate_yield
      yield
    ensure
      __core_mutex_unlock
    end
  end
end
