# frozen_string_literal: true

module MTik
  ## Bounded pool of authenticated connections to ONE device.
  ##
  ## Opening a connection costs TCP + (TLS) + login + version query, i.e.
  ## several round trips, and every login is written to the router log.
  ## Reusing connections removes all of that from the hot path.
  ##
  ##   POOL = MTik::Pool.new(host: ip, user: u, pass: p, size: 4,
  ##                         unencrypted_plaintext: true, cmd_timeout: 30)
  ##   POOL.with { |conn| conn.call('/ppp/active/print', proplist: %w[name address]) }
  ##
  ## * Fiber and thread safe (Mutex/ConditionVariable cooperate with the
  ##   Fiber::Scheduler), so it works the same in Puma/Sidekiq threads and in
  ##   Async/Falcon fibers.
  ## * Broken connections (network error, timeout, fatal) are discarded and
  ##   transparently replaced on the next checkout.
  ## * Idle connections older than +idle_timeout+ or +max_lifetime+ are
  ##   recycled (NAT/firewalls silently drop idle TCP sessions).
  ## * Connection attempts go through a CircuitBreaker so an offline router
  ##   fails fast instead of piling up waiting workers.
  ## * Remember that one connection is already multiplexed: many fibers can
  ##   share it. Size the pool for *parallel long-running* commands, not for
  ##   the number of fibers.
  class Pool
    Stats = Data.define(:size, :created, :idle, :in_use, :waiting, :circuit)

    attr_reader :size, :breaker

    def initialize(size: 5, checkout_timeout: 10, idle_timeout: 120, max_lifetime: 3600,
                   circuit_breaker: true, **connection_options)
      raise ArgumentError, 'size must be >= 1' if size < 1

      @size             = size
      @checkout_timeout = checkout_timeout
      @idle_timeout     = idle_timeout
      @max_lifetime     = max_lifetime
      @options          = connection_options.merge(connect: true)
      @breaker = case circuit_breaker
                 when CircuitBreaker then circuit_breaker
                 when true then CircuitBreaker.new("#{connection_options[:host]}:#{connection_options[:port]}")
                 when Hash then CircuitBreaker.new(connection_options[:host], **circuit_breaker)
                 end
      @idle     = [] # LIFO: hottest connection first
      @created  = 0
      @waiting  = 0
      @lock     = Mutex.new
      @released = ConditionVariable.new
      @closed   = false
    end

    ## Check a connection out, yield it, check it back in. If the block
    ## raises a connection level error the connection is discarded.
    def with(timeout: @checkout_timeout)
      conn = checkout(timeout: timeout)
      healthy = false
      begin
        result = yield conn
        healthy = true
        result
      rescue TrapError, LoginError
        healthy = true # router answered: the connection itself is fine
        raise
      ensure
        checkin(conn, healthy: healthy && conn.connected?)
      end
    end

    def checkout(timeout: @checkout_timeout)
      deadline = timeout && Transport.monotonic + timeout
      loop do
        stale = []
        conn = nil
        create = false
        @lock.synchronize do
          raise ConnectionError, 'Pool is shut down' if @closed

          while (candidate = @idle.pop)
            if usable?(candidate)
              conn = candidate
              break
            end
            stale << candidate
            @created -= 1
          end

          if conn.nil?
            if @created < @size
              @created += 1
              create = true
            else
              left = deadline && deadline - Transport.monotonic
              raise PoolTimeoutError, "No connection available for #{@options[:host]} in #{timeout}s" if left && left <= 0

              @waiting += 1
              begin
                @released.wait(@lock, left)
              ensure
                @waiting -= 1
              end
            end
          end
        end
        stale.each(&:close)
        return conn if conn
        return open_connection if create
      end
    end

    def checkin(conn, healthy: true)
      keep = false
      @lock.synchronize do
        if healthy && !@closed && conn.connected? && conn.outstanding.zero?
          @idle.push(conn)
          keep = true
        else
          @created -= 1
        end
        @released.signal
      end
      conn.close unless keep
      nil
    end

    ## Close every idle connection; connections in use are closed on checkin.
    def shutdown
      idle = @lock.synchronize do
        @closed = true
        list = @idle.dup
        @idle.clear
        @created -= list.size
        @released.broadcast
        list
      end
      idle.each(&:quit)
      nil
    end

    ## Drop idle connections that are past their idle/lifetime limits.
    def reap
      stale = @lock.synchronize do
        old, @idle = @idle.partition { |c| !usable?(c) }
        @created -= old.size
        old
      end
      stale.each(&:close)
      stale.size
    end

    def stats
      @lock.synchronize do
        Stats.new(size: @size, created: @created, idle: @idle.size, in_use: @created - @idle.size,
                  waiting: @waiting, circuit: @breaker&.state)
      end
    end

    private

    def open_connection
      conn = @breaker ? @breaker.call { Connection.new(**@options) } : Connection.new(**@options)
      conn
    rescue StandardError
      @lock.synchronize do
        @created -= 1
        @released.signal
      end
      raise
    end

    def usable?(conn)
      return false unless conn.connected?

      now = Transport.monotonic
      return false if @idle_timeout && now - conn.last_used_at > @idle_timeout
      return false if @max_lifetime && now - conn.created_at > @max_lifetime

      true
    end
  end
end
