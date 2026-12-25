module QPACK
  # Base class of every error raised because of what a peer sent.
  #
  # Misuse of this library by the calling program raises `ArgumentError`
  # instead.
  class Error < Exception
  end
end
