# Logger accepts an IO-like destination only when write and close both exist.
# This request-owned facade does not own the underlying Host output stream.
class Host::Rack::Errors
  def close
    nil
  end
end
