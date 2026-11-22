# frozen_string_literal: true

module MTik
  ## Per host circuit breaker. After +threshold+ consecutive failures the
  ## circuit opens and calls fail immediately with MTik::CircuitOpenError for
  ## +cooldown+ seconds, instead of each worker blocking +conn_timeout+
  ## seconds on a router that is offline. After the cool-down one trial call
  ## is let through (half-open): success closes the circuit, failure opens it
  ## again.
  ##
  ##   BREAKERS = MTik::CircuitBreaker::Registry.new(threshold: 3, cooldown: 30)
  ##   BREAKERS.for(server.ip).call { MTik::Connection.new(...) }
  class CircuitBreaker
    ## Errors that count as a failure of the device (not of our code).
    FAILURES = [MTik::ConnectionError, MTik::LoginError, SystemCallError, SocketError, IOError].freeze

    attr_reader :name, :threshold, :cooldown, :failures, :opened_at

    def initialize(name = nil, threshold: 5, cooldown: 30, failures: FAILURES)
      @name       = name
      @threshold  = threshold
      @cooldown   = cooldown
      @tracked    = failures
      @lock       = Mutex.new
      @failures   = 0
      @opened_at  = nil
      @trial      = false
    end

    def state
      @lock.synchronize { current_state }
    end

    def open? = state == :open
    def closed? = state == :closed

    def call
      @lock.synchronize do
        case current_state
        when :open
          raise CircuitOpenError, "Circuit open for #{@name || 'device'}: #{@failures} consecutive failures, " \
                                  "retry in #{retry_in.ceil}s"
        when :half_open
          raise CircuitOpenError, "Circuit half-open for #{@name || 'device'}: trial in progress" if @trial

          @trial = true
        end
      end

      begin
        result = yield
      rescue *@tracked => e
        record_failure
        raise e
      rescue StandardError
        @lock.synchronize { @trial = false }
        raise
      end
      record_success
      result
    end

    def reset!
      @lock.synchronize do
        @failures = 0
        @opened_at = nil
        @trial = false
      end
    end

    def record_success
      @lock.synchronize do
        @failures = 0
        @opened_at = nil
        @trial = false
      end
    end

    def record_failure
      @lock.synchronize do
        @failures += 1
        @trial = false
        @opened_at = Transport.monotonic if @failures >= @threshold
      end
    end

    private

    def current_state
      return :closed unless @opened_at

      retry_in.positive? ? :open : :half_open
    end

    def retry_in = (@opened_at + @cooldown) - Transport.monotonic

    ## Thread/fiber safe map host => breaker.
    class Registry
      def initialize(**options)
        @options  = options
        @breakers = {}
        @lock     = Mutex.new
      end

      def for(key) = @lock.synchronize { @breakers[key] ||= CircuitBreaker.new(key, **@options) }
      def reset! = @lock.synchronize { @breakers.clear }
      def size = @lock.synchronize { @breakers.size }
    end
  end
end
