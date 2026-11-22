# frozen_string_literal: true

module MTik
  ## Base class for every error raised by this library. Code that rescues
  ## +MTik::Error+ keeps working with every subclass below.
  class Error < RuntimeError; end

  ## Network level failure: connection closed, reset, broken pipe, EOF,
  ## TLS failure... The connection is closed when this is raised and must
  ## not be reused (a new one has to be created).
  class ConnectionError < Error; end

  ## No data/progress inside the configured time window. The connection is
  ## closed when this is raised because the stream state is unknown.
  class TimeoutError < ConnectionError; end

  ## Authentication failed (bad user/password, API user without policy...).
  ## Message always starts with "Login failed:" for backwards compatibility.
  class LoginError < Error; end

  ## The device sent something that violates the API protocol.
  class ProtocolError < ConnectionError; end

  ## The device sent an untagged '!fatal' sentence (connection is closed).
  class FatalError < ConnectionError; end

  ## The circuit breaker for a host is open: too many consecutive failures,
  ## calls fail fast until the cool-down expires.
  class CircuitOpenError < ConnectionError; end

  ## Pool could not hand out a connection in time.
  class PoolTimeoutError < TimeoutError; end

  ## A command answered with '!trap'. Only raised by the "bang" helpers
  ## (MTik::Connection#call / #get_reply!). The classic API keeps returning
  ## the trap sentence inside the reply, as it always did.
  class TrapError < Error
    attr_reader :sentence, :command

    def initialize(command, sentence)
      @command  = command
      @sentence = sentence
      message   = sentence && sentence['message'] || 'unknown error'
      super("Trap while executing '#{command}': #{message}")
    end

    def category
      @sentence && @sentence['category']
    end
  end
end
