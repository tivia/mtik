# frozen_string_literal: true

require 'socket'
require 'openssl'
require 'io/wait'

module MTik
  ## Socket/TLS layer with deadlines.
  ##
  ## Everything here is built on non-blocking primitives (+connect_nonblock+,
  ## +read_nonblock+, +write_nonblock+, +IO#wait_readable+/+wait_writable+ and
  ## +Addrinfo.getaddrinfo+). On Ruby >= 3.0 these are hooked by the
  ## Fiber::Scheduler, so when the code runs inside an Async reactor (Falcon,
  ## async-websocket, Async { }...) a fiber waiting for a router *yields* and
  ## thousands of routers can be served concurrently by a single thread. Outside
  ## a scheduler (Rails/Puma/Sidekiq threads, Ruby 2.7) the very same code
  ## simply blocks the current thread, as before. No dependency on +async+.
  class Transport
    READ_CHUNK = 64 * 1024

    CONNECT_ERRORS = [
      Errno::ECONNREFUSED, Errno::ETIMEDOUT, Errno::EHOSTUNREACH,
      Errno::ENETUNREACH, Errno::EADDRNOTAVAIL, Errno::ECONNRESET
    ].freeze

    IO_ERRORS = [
      IOError, EOFError, SystemCallError, OpenSSL::SSL::SSLError
    ].freeze

    def self.monotonic
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    attr_reader :host, :port

    def initialize(host:, port:, connect_timeout:, ssl: false, ssl_options: {}, keepalive: true)
      @host            = host
      @port            = Integer(port)
      @connect_timeout = connect_timeout
      @ssl             = ssl
      @ssl_options     = ssl_options || {}
      @keepalive       = keepalive
      @sock            = nil
      @io              = nil
    end

    def open?
      !@io.nil? && !@io.closed?
    end

    def ssl?
      @ssl
    end

    ## Opens the TCP (and TLS) connection. Raises the same +Errno+ / +SocketError+
    ## exceptions the classic gem raised so existing rescue clauses keep working:
    ## Errno::ETIMEDOUT on timeout, Errno::ECONNREFUSED, Errno::EHOSTUNREACH...
    def connect
      deadline = @connect_timeout && Transport.monotonic + @connect_timeout
      @sock = tcp_connect(deadline)
      tune_socket(@sock)
      @io = @ssl ? tls_handshake(@sock, deadline) : @sock
      self
    rescue StandardError
      close
      raise
    end

    ## Writes the whole buffer (handles partial writes, which the old
    ## +sock.send(data, 0)+ silently ignored).
    def write(data, timeout)
      ensure_open!
      deadline = timeout && Transport.monotonic + timeout
      data = data.b
      until data.empty?
        result = @io.write_nonblock(data, exception: false)
        case result
        when :wait_writable then wait(:wait_writable, deadline, 'write')
        when :wait_readable then wait(:wait_readable, deadline, 'write')
        else data = data.byteslice(result, data.bytesize - result)
        end
      end
      true
    rescue *IO_ERRORS => e
      raise translate(e, 'writing to')
    end

    ## Reads whatever is available (up to READ_CHUNK bytes), waiting at most
    ## +timeout+ seconds for the first byte.
    def read(timeout)
      ensure_open!
      deadline = timeout && Transport.monotonic + timeout
      loop do
        result = @io.read_nonblock(READ_CHUNK, exception: false)
        case result
        when :wait_readable then wait(:wait_readable, deadline, 'read')
        when :wait_writable then wait(:wait_writable, deadline, 'read')
        when nil then raise ConnectionError, "Connection closed by device #{@host}:#{@port} (EOF)"
        else return result
        end
      end
    rescue *IO_ERRORS => e
      raise translate(e, 'reading from')
    end

    def close
      io   = @io
      sock = @sock
      @io = @sock = nil
      begin
        io.close if io && !io.closed?
      rescue StandardError
        nil
      end
      begin
        sock.close if sock && !sock.closed?
      rescue StandardError
        nil
      end
      nil
    end

    private

    def ensure_open!
      raise ConnectionError, "Connection to #{@host}:#{@port} is closed" unless open?
    end

    def remaining(deadline)
      return nil unless deadline

      left = deadline - Transport.monotonic
      left.positive? ? left : 0
    end

    def wait(kind, deadline, op)
      left = remaining(deadline)
      if left && left <= 0
        raise TimeoutError, "Timeout while waiting to #{op} #{@host}:#{@port}"
      end
      # Wait on the raw socket (an SSLSocket may not implement wait_*).
      return if @sock.public_send(kind, left)

      raise TimeoutError, "Timeout while waiting to #{op} #{@host}:#{@port}"
    end

    ## Try every resolved address (IPv4/IPv6) until one connects or the
    ## deadline expires.
    def tcp_connect(deadline)
      addrs = Addrinfo.getaddrinfo(@host, @port, nil, :STREAM)
      raise SocketError, "getaddrinfo: no address for #{@host}" if addrs.empty?

      last_error = nil
      addrs.each do |addr|
        left = remaining(deadline)
        raise Errno::ETIMEDOUT, "connect to #{@host}:#{@port}" if left && left <= 0

        begin
          return connect_addr(addr, left)
        rescue *CONNECT_ERRORS => e
          last_error = e
        end
      end
      raise last_error
    end

    def connect_addr(addr, timeout)
      sock = Socket.new(addr.afamily, Socket::SOCK_STREAM, 0)
      begin
        case sock.connect_nonblock(addr, exception: false)
        when :wait_writable
          unless sock.wait_writable(timeout)
            raise Errno::ETIMEDOUT, "connect to #{@host}:#{@port}"
          end

          # Raises the real error (ECONNREFUSED...) or returns on success:
          begin
            sock.connect_nonblock(addr)
          rescue Errno::EISCONN
            nil
          end
        end
        sock
      rescue StandardError
        sock.close unless sock.closed?
        raise
      end
    end

    def tune_socket(sock)
      sock.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
      return unless @keepalive

      sock.setsockopt(Socket::SOL_SOCKET, Socket::SO_KEEPALIVE, true)
      # Detect dead peers (router rebooted, NAT entry expired) in ~2 minutes
      # instead of the OS default (~2 hours). Linux only constants.
      if Socket.const_defined?(:TCP_KEEPIDLE)
        sock.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_KEEPIDLE, 60)
        sock.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_KEEPINTVL, 10)
        sock.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_KEEPCNT, 6)
      end
    rescue SystemCallError
      nil
    end

    def ssl_context
      opts = @ssl_options
      ctx = OpenSSL::SSL::SSLContext.new
      ctx.min_version = opts.fetch(:min_version, OpenSSL::SSL::TLS1_2_VERSION) if ctx.respond_to?(:min_version=)
      if opts[:anonymous]
        # RouterOS api-ssl WITHOUT a certificate only speaks anonymous DH.
        # It encrypts but does NOT authenticate the router (MITM possible).
        ctx.ciphers = 'ADH:@SECLEVEL=0'
        ctx.verify_mode = OpenSSL::SSL::VERIFY_NONE
      else
        ctx.ciphers = opts.fetch(:ciphers, 'HIGH:!aNULL:!eNULL:!MD5:!RC4:!3DES')
        if opts[:verify]
          ctx.verify_mode = OpenSSL::SSL::VERIFY_PEER
          store = OpenSSL::X509::Store.new
          store.set_default_paths
          store.add_file(opts[:ca_file]) if opts[:ca_file]
          store.add_path(opts[:ca_path]) if opts[:ca_path]
          ctx.cert_store = store
          ctx.verify_hostname = opts.fetch(:verify_hostname, true) if ctx.respond_to?(:verify_hostname=)
        else
          ctx.verify_mode = OpenSSL::SSL::VERIFY_NONE
        end
      end
      ctx.cert = opts[:cert] if opts[:cert]
      ctx.key  = opts[:key]  if opts[:key]
      ctx
    end

    def tls_handshake(sock, deadline)
      ssl = OpenSSL::SSL::SSLSocket.new(sock, ssl_context)
      ssl.sync_close = true
      ssl.hostname = (@ssl_options[:hostname] || @host) if ssl.respond_to?(:hostname=)
      @io = ssl
      loop do
        case ssl.connect_nonblock(exception: false)
        when :wait_readable then wait(:wait_readable, deadline, 'TLS handshake with')
        when :wait_writable then wait(:wait_writable, deadline, 'TLS handshake with')
        else break
        end
      end
      if @ssl_options[:verify] && @ssl_options.fetch(:verify_hostname, true)
        ssl.post_connection_check(@ssl_options[:hostname] || @host)
      end
      ssl
    rescue OpenSSL::SSL::SSLError => e
      raise ConnectionError, "Cannot establish SSL connection with #{@host}:#{@port}: #{e.message}"
    rescue TimeoutError
      raise Errno::ETIMEDOUT, "TLS handshake with #{@host}:#{@port}"
    end

    def translate(error, op)
      return error if error.is_a?(MTik::Error)

      case error
      when Errno::ECONNRESET, Errno::EPIPE, Errno::ECONNABORTED
        ConnectionError.new("Connection reset by peer while #{op} #{@host}:#{@port} (#{error.class})")
      when EOFError
        ConnectionError.new("Connection closed by device #{@host}:#{@port} (EOF)")
      when Errno::ETIMEDOUT
        TimeoutError.new("Timeout while #{op} #{@host}:#{@port}")
      else
        ConnectionError.new("I/O error while #{op} #{@host}:#{@port}: #{error.class}: #{error.message}")
      end
    end
  end
end
