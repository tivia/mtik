# frozen_string_literal: true

require 'digest/md5'
require 'uri'

module MTik
  ## A connection to one RouterOS device.
  ##
  ## == Concurrency model
  ##
  ## Every request is tagged, so many requests can be in flight on the same
  ## connection at once. Any number of fibers (or threads) may share one
  ## connection: whichever waiter finds the socket idle becomes the *reader*,
  ## reads one sentence *without holding any lock*, routes it to the request
  ## that owns the tag and wakes everybody up (ConditionVariable). Callbacks
  ## always run in the fiber that waits for that request, never inside the
  ## reader, so a callback may freely issue new commands on the same
  ## connection (e.g. '/cancel').
  ##
  ## Under a Fiber::Scheduler (Async, Falcon) waiting for the router yields
  ## the fiber; in plain threads it blocks only the calling thread.
  ##
  ## == Failure model
  ##
  ## * Network errors, idle timeouts (+cmd_timeout+) and protocol violations
  ##   leave the stream in an unknown state: the connection is closed and
  ##   *every* pending request fails with the same error. Nothing is retried
  ##   automatically because RouterOS commands are not idempotent.
  ## * A per call deadline (+timeout:+ in #call / #wait_for_request) only
  ##   cancels that request on the router ('/cancel') and raises
  ##   MTik::TimeoutError for that caller; the connection stays usable.
  class Connection
    DEFAULT_ENCODING = 'ISO-8859-1'
    SENSITIVE_WORD   = /\A=(password|response)=/

    attr_reader :host, :port, :user, :conn_timeout, :cmd_timeout, :encoding,
                :requests, :created_at, :last_used_at

    ## Open a connection, yield it and always close it.
    def self.open(**args)
      conn = new(**args)
      return conn unless block_given?

      begin
        yield conn
      ensure
        conn.close
      end
    end

    ## Options (all keyword arguments, string keys are accepted as well):
    ## +host+::                  (required) hostname or IP
    ## +port+::                  default 8728 (8729 with ssl)
    ## +user+:: / +pass+::       credentials (default 'admin' / '')
    ## +ssl+::                   use API-SSL
    ## +ssl_verify+::            verify the router certificate (default false)
    ## +ssl_ca_file+::, +ssl_ca_path+::, +ssl_hostname+::, +ssl_ciphers+::,
    ## +ssl_min_version+::       TLS tuning
    ## +ssl_anonymous+::         RouterOS api-ssl without certificate (ADH)
    ## +unencrypted_plaintext+:: allow the post-6.43 login (password in clear
    ##                           text) without SSL. The misspelled
    ##                           +unecrypted_plaintext+ is also accepted.
    ## +conn_timeout+::          seconds to resolve + connect + TLS (default 60)
    ## +cmd_timeout+::           max seconds without receiving any byte while a
    ##                           reply is expected (default 60)
    ## +encoding+::              device charset (default 'ISO-8859-1': values
    ##                           are converted to/from UTF-8). Use 'UTF-8' for
    ##                           RouterOS 7 with UTF-8 names, or nil/:binary to
    ##                           get raw bytes.
    ## +max_word_size+::         reject words bigger than this (default 16 MiB)
    ## +connect_retries+::       retries for transient connect errors (default 0)
    ## +fetch_version+::         read /system/resource on login (default true,
    ##                           otherwise #os_version is loaded lazily)
    ## +keepalive+::             TCP keepalive (default true)
    ## +logger+::                Logger (default MTik.logger)
    ## +connect+::               false to skip connect/login in the constructor
    def initialize(args = nil, **kwargs)
      opts = (args || {}).merge(kwargs).transform_keys(&:to_sym)

      @host = opts[:host].to_s
      raise ArgumentError, 'host is required' if @host.empty?

      @use_ssl         = opts.fetch(:ssl, MTik::USE_SSL) ? true : false
      @port            = Integer(opts[:port] || (@use_ssl ? MTik::PORT_SSL : MTik::PORT))
      @user            = (opts[:user] || MTik::USER).to_s
      @pass            = (opts[:pass] || MTik::PASS).to_s
      @plaintext_login = opts[:unencrypted_plaintext] || opts[:unecrypted_plaintext] || opts[:plaintext_login] ? true : false
      @conn_timeout    = opts[:conn_timeout] || MTik::CONN_TIMEOUT
      @cmd_timeout     = opts[:cmd_timeout]  || MTik::CMD_TIMEOUT
      @encoding        = normalize_encoding(opts.key?(:encoding) ? opts[:encoding] : DEFAULT_ENCODING)
      @connect_retries = Integer(opts[:connect_retries] || 0)
      @fetch_version   = opts.fetch(:fetch_version, true)
      @keepalive       = opts.fetch(:keepalive, true)
      @logger          = opts[:logger]
      @ssl_options     = {
        verify: opts[:ssl_verify], ca_file: opts[:ssl_ca_file], ca_path: opts[:ssl_ca_path],
        hostname: opts[:ssl_hostname], anonymous: opts[:ssl_anonymous],
        verify_hostname: opts.fetch(:ssl_verify_hostname, true),
        cert: opts[:ssl_cert], key: opts[:ssl_key]
      }.compact
      @ssl_options[:ciphers]     = opts[:ssl_ciphers] if opts[:ssl_ciphers]
      @ssl_options[:min_version] = opts[:ssl_min_version] if opts[:ssl_min_version]

      @decoder   = Protocol::Decoder.new(max_word_size: opts[:max_word_size] || 16 * 1024 * 1024)
      @decode    = build_decoder
      @requests  = {}
      @mailbox   = [] # requests with undelivered sentences (legacy wait_* API)
      @lock      = Mutex.new
      @changed   = ConditionVariable.new
      @write_lock = Mutex.new
      @reading   = false
      @broken    = nil
      @transport = nil
      @os_version = nil
      @created_at = @last_used_at = Transport.monotonic

      login unless opts[:connect] == false
    rescue StandardError
      close if @transport
      raise
    end

    # -- state ----------------------------------------------------------------

    def connected? = !@transport.nil? && @transport.open? && @broken.nil?
    def ssl? = @use_ssl
    def outstanding = @lock.synchronize { @requests.size }

    ## Password is intentionally excluded from #inspect (it used to leak into
    ## logs and error trackers through exception messages).
    def pass = @pass
    def inspect = "#<MTik::Connection #{@user}@#{@host}:#{@port}#{' ssl' if @use_ssl} " \
                  "#{connected? ? 'connected' : 'closed'} outstanding=#{@requests.size}>"
    alias to_s inspect

    ## RouterOS version ('6.49.10 (long-term)', '7.15.3 (stable)'...).
    def os_version
      return @os_version if @os_version || !connected?

      load_os_version
      @os_version
    end

    ## Major version as Integer (6, 7...) or nil.
    def os_major = os_version&.to_i
    def v7? = os_major.to_i >= 7

    # -- connect / login ------------------------------------------------------

    ## Opens the TCP/TLS connection. Raises Errno::ECONNREFUSED, ETIMEDOUT,
    ## EHOSTUNREACH, ENETUNREACH, SocketError... exactly like the classic gem.
    def connect
      return self if connected?

      close_transport
      attempt = 0
      begin
        @transport = Transport.new(host: @host, port: @port, connect_timeout: @conn_timeout,
                                   ssl: @use_ssl, ssl_options: @ssl_options,
                                   keepalive: @keepalive).connect
      rescue Errno::ETIMEDOUT, Errno::EHOSTUNREACH, Errno::ENETUNREACH, Errno::ECONNRESET => e
        attempt += 1
        raise if attempt > @connect_retries

        backoff = [0.2 * (2**(attempt - 1)), 5].min * (0.5 + rand / 2)
        log(:warn) { "connect to #{@host}:#{@port} failed (#{e.class}), retry #{attempt}/#{@connect_retries} in #{backoff.round(2)}s" }
        sleep(backoff) # fiber scheduler aware
        retry
      end
      @decoder.reset
      @broken = nil
      self
    end

    ## Connect (if needed) and authenticate.
    def login
      connect
      if @use_ssl || @plaintext_login
        reply = get_reply('/login', "=name=#{@user}", "=password=#{@pass}")
        check_login_trap!(reply)
        challenge = reply.find_sentence('ret')&.fetch('ret')
        md5_login(challenge) if challenge # pre-6.43 router answered with a challenge
      else
        reply = get_reply('/login')
        check_login_trap!(reply)
        challenge = reply.find_sentence('ret')&.fetch('ret')
        unless challenge
          raise LoginError, 'Login failed: the device requires the post-6.43 login method; ' \
                            'use ssl: true or unencrypted_plaintext: true.'
        end

        md5_login(challenge)
      end
      load_os_version if @fetch_version
      self
    rescue FatalError => e
      close
      raise LoginError, "Login failed: #{e.message}"
    rescue StandardError
      close
      raise
    end

    def hex2bin(str) = [str.length.odd? ? "0#{str}" : str].pack('H*')

    # -- sending --------------------------------------------------------------

    def request_each(command, *args, &callback) = send_request(false, command, *args, &callback)
    def request(command, *args, &callback) = send_request(true, command, *args, &callback)

    ## Send a request without waiting. +await_completion+ may also be an
    ## unsent MTik::Request, in which case +command+/+args+ are appended to it.
    def send_request(await_completion, command, *args, &callback)
      if await_completion.is_a?(Request)
        req = await_completion
        raise Error, 'Cannot MTik#send_request() with an already-completed MTik::Request object.' if req.done?

        req.addarg(command)
        req.addargs(*args)
      else
        req = Request.new(await_completion, command, *args, &callback)
      end
      req.conn(self)
      req.send
    end

    ## Serialize and write a request (called by Request#send).
    def xmit(req)
      ensure_usable!
      data = req.request
      debug_sentence('<<<', req)
      @lock.synchronize { @requests[req.tag] = req }
      begin
        @write_lock.synchronize { @transport.write(data, @cmd_timeout) }
      rescue MTik::Error => e
        fail_all!(e)
        raise
      end
      @last_used_at = Transport.monotonic
      req
    end

    ## Words converted to the device charset (characters that do not exist
    ## in it are replaced by '?' instead of raising).
    def encode_words(words)
      words.map do |w|
        if @encoding.nil? || w.encoding == Encoding::BINARY
          w.b # raw bytes given by the caller are sent untouched
        elsif @encoding == Encoding::UTF_8
          w.encode(Encoding::UTF_8, invalid: :replace, undef: :replace).b
        else
          w.encode(@encoding, invalid: :replace, undef: :replace, replace: '?').b
        end
      end
    end

    # -- waiting --------------------------------------------------------------

    ## Wait until +req+ completes, running its callbacks in the current fiber.
    ## +timeout+ is an optional overall deadline for this request only.
    def wait_for_request(req, timeout: nil)
      deadline = timeout && Transport.monotonic + timeout
      loop do
        deliver(req)
        break if req.done? && req.inbox.empty?

        pump_until(deadline) { !req.inbox.empty? || req.done? }
      rescue TimeoutError => e
        raise unless e.is_a?(DeadlineExceeded)

        abandon(req)
        raise TimeoutError, "Time-out (#{timeout}s) waiting for reply to '#{req.command}'"
      end
      raise req.error if req.error && !(req.command == '/quit' && req.error.is_a?(FatalError))

      req
    ensure
      # Caller left early (Async task stopped, `break`/exception in a
      # callback...): cancel on the router and drop late replies, so nothing
      # leaks and the stream stays consistent for the other users.
      abandon(req) unless req.done?
    end

    ## Read at least one sentence and run the callbacks of every request
    ## that received data (classic event-loop style API).
    def wait_for_reply
      if @lock.synchronize { @requests.empty? && @mailbox.empty? }
        raise Error, 'Cannot retrieve reply--No request was made.'
      end

      pump_until(nil) { !@mailbox.empty? }
      deliver_all
    end

    ## Keep reading until every outstanding request completed.
    def wait_all
      wait_for_reply until @lock.synchronize { @requests.empty? }
      deliver_all
    end

    ## Send +command+, wait for '!done' and return the MTik::Reply.
    ## Traps are returned inside the reply (classic behaviour).
    def get_reply(command, *args, &callback)
      req = send_request(true, command, *args, &callback)
      wait_for_request(req)
      req.reply
    end

    ## Like #get_reply but the callback runs for every sentence.
    def get_reply_each(command, *args, &callback)
      req = send_request(false, command, *args, &callback)
      wait_for_request(req)
      req.reply
    end

    ## Like #get_reply but raises MTik::TrapError on '!trap'.
    def get_reply!(command, *args, &callback)
      reply = get_reply(command, *args, &callback)
      raise TrapError.new(command, reply.trap) if reply.trap?

      reply
    end

    ## Modern, injection safe API. Returns an Array of Hashes (only the data
    ## of '!re' sentences) or, for commands that return '=ret=' (add,
    ## count-only), use #call_ret. Raises MTik::TrapError on '!trap'.
    ##
    ##   conn.call('/ppp/secret/print', query: { name: login }, proplist: %w[.id name])
    ##   conn.call('/ppp/secret/set', { '.id' => id, 'disabled' => 'yes' })
    ##
    ## Keys are validated (letters, digits, '.', '-', '_'), values are sent
    ## verbatim as length-prefixed words, so no value can inject another
    ## parameter, query or command.
    def call(command, params = nil, query: nil, proplist: nil, timeout: nil)
      words = build_words(params, query, proplist)
      req = send_request(true, command, *words)
      wait_for_request(req, timeout: timeout)
      raise TrapError.new(command, req.reply.trap) if req.reply.trap?

      req.reply.records
    end

    ## Same as #call but returns the '=ret=' value (new .id, count...).
    def call_ret(command, params = nil, query: nil, timeout: nil)
      words = build_words(params, query, nil)
      req = send_request(true, command, *words)
      wait_for_request(req, timeout: timeout)
      raise TrapError.new(command, req.reply.trap) if req.reply.trap?

      req.reply.ret
    end

    ## Streams '!re' sentences of a long running command (monitor-traffic,
    ## listen, interval=...) to the block. Return :stop (or call +stop.call+)
    ## from the block to cancel the command on the router.
    def stream(command, params = nil, query: nil, proplist: nil)
      stopped = false
      words = build_words(params, query, proplist)
      req = send_request(false, command, *words) do |r, sentence|
        next unless sentence.key?('!re') && !stopped

        record = sentence.reject { |k, _| k == '!re' || k == '.tag' }
        if yield(record) == :stop && r.sent?
          stopped = true
          r.cancel
        end
      end
      wait_for_request(req)
      trap = req.reply.trap
      raise TrapError.new(command, trap) if trap && !stopped

      nil
    end

    # -- closing --------------------------------------------------------------

    ## Politely ends the session ('/quit') and closes the socket.
    def quit
      get_reply('/quit') if connected?
    rescue MTik::Error, SystemCallError
      nil
    ensure
      close
    end

    ## Closes the socket. Pending requests fail with MTik::ConnectionError.
    def close
      fail_all!(ConnectionError.new("Connection to #{@host}:#{@port} closed")) if @transport
      close_transport
      nil
    end

    # -- legacy helpers -------------------------------------------------------

    def cbyte(str, offset) = str.b.getbyte(offset)

    ## Parse one word from a binary string: returns [bytes_consumed, word] or
    ## [0, nil] when more data is needed.
    def get_tikword(data)
      raise ArgumentError, "bad argument: expected String but got #{data.class}" unless data.is_a?(String)

      decoder = Protocol::Decoder.new(max_word_size: Protocol::MAX_WORD_SIZE)
      decoder << data
      word = decoder.send(:next_word)
      word ? [data.bytesize - decoder.buffered_bytes, word] : [0, nil]
    rescue ProtocolError => e
      raise ArgumentError, "bad argument: #{e.message}"
    end

    ## Make the router download +url+ to +filename+ ('/tool/fetch'),
    ## reporting progress to the block: (status, total, bytes, request).
    def fetch(url, filename = nil, timeout = nil, &callback)
      uri = URI(url)
      filename ||= File.basename(uri.path)
      total = bytes = oldbytes = 0
      done = false
      lastactivity = Transport.monotonic

      command = if @os_version && MTik.version_compare(@os_version, '4.9') < 1
                  words = ['/tool/fetch', "=mode=#{uri.scheme}",
                           "=src-path=#{uri.path}#{"?#{uri.query}" if uri.query && !uri.query.empty?}",
                           "=dst-path=#{filename}"]
                  words << '=port=80' if uri.scheme == 'http'
                  words << '=port=443' if uri.scheme == 'https'
                  words
                else
                  ['/tool/fetch', "=url=#{url}", "=dst-path=#{filename}"]
                end

      get_reply_each(*command) do |r, s|
        if s.key?('!re') && !done
          status = s['status'] or raise Error, "Unknown response to '/tool/fetch': missing 'status' in response."
          case status
          when 'downloading'
            total = s['total'].to_i
            bytes = s['downloaded'].to_i
            if bytes != oldbytes
              oldbytes = bytes
              lastactivity = Transport.monotonic
            elsif timeout.to_f.positive? && Transport.monotonic - lastactivity > timeout && r.sent?
              r.cancel # stalled
            end
            callback&.call(status, total, bytes, r)
          when 'connecting', 'requesting'
            callback&.call(status, 0, 0, r)
          when 'failed', 'finished'
            bytes = total if status == 'finished'
            callback&.call(status, total, bytes, r)
            done = true
            r.cancel if r.sent?
          else
            raise Error, "Unknown status in '/tool/fetch' response: '#{status}'"
          end
        elsif s.key?('!trap') && !done
          callback&.call(s['message'], total, bytes, r)
        end
      end
    end

    ## Compare the current values of a section ('/ip/dns') with
    ## +keyvaluepairs+ ({String|Regexp|Array => String|Proc}) and set the
    ## ones that differ. The block receives (path, old_value, new_value).
    def update_values(cmdpath, keyvaluepairs, &callback)
      current = get_reply!("#{cmdpath}/getall").find_sentence('!re') || {}
      changes = {}
      keyvaluepairs.each do |matcher, value|
        Array(matcher).each do |m|
          keys = case m
                 when String then current.key?(m) ? [m] : []
                 when Regexp then current.keys.grep(m)
                 else raise Error, "Invalid settings match class '#{m.class}' (expected Regexp or String)"
                 end
          keys.each do |key|
            wanted = case value
                     when Proc then value.call(key, current[key])
                     when String then value
                     else raise Error, "Invalid settings value class '#{value.class}' (expected String or Proc)"
                     end
            changes[key] = wanted if current[key] != wanted
          end
        end
      end
      changes.each do |key, wanted|
        get_reply!("#{cmdpath}/set", "=#{key}=#{wanted}")
        callback&.call("#{cmdpath}/#{key}", current[key], wanted)
      end
      changes
    end

    private

    ## Raised internally when a per-call deadline (not the idle timeout)
    ## expires; the connection is still healthy in that case.
    class DeadlineExceeded < TimeoutError; end
    private_constant :DeadlineExceeded

    def ensure_usable!
      raise @broken if @broken
      raise ConnectionError, "Not connected to #{@host}:#{@port}" unless @transport&.open?
    end

    ## Block until +ready+ is true. The first waiter that finds nobody
    ## reading becomes the reader for one sentence.
    def pump_until(deadline, &ready)
      @lock.synchronize do
        loop do
          return if ready.call
          raise @broken if @broken
          break unless @reading

          left = deadline && deadline - Transport.monotonic
          raise DeadlineExceeded, 'deadline exceeded' if left && left <= 0

          @changed.wait(@lock, left)
        end
        @reading = true
      end

      begin
        read_and_route(deadline)
      ensure
        @lock.synchronize do
          @reading = false
          @changed.broadcast
        end
      end
    end

    def read_and_route(deadline)
      words = @decoder.next_sentence
      until words
        idle = @cmd_timeout
        left = deadline && deadline - Transport.monotonic
        raise DeadlineExceeded, 'deadline exceeded' if left && left <= 0

        limited = left && (idle.nil? || left < idle)
        begin
          @decoder << @transport.read(limited ? left : idle)
        rescue TimeoutError
          # Bytes already received stay in the decoder, so stopping here on
          # a per call deadline does not corrupt the stream.
          raise DeadlineExceeded, 'deadline exceeded' if limited

          raise TimeoutError, timeout_message
        end
        words = @decoder.next_sentence
      end
      @last_used_at = Transport.monotonic
      sentence = Protocol.sentence_to_hash(words, @decode)
      debug_sentence('>>>', sentence)
      @lock.synchronize { route(sentence) }
    rescue DeadlineExceeded
      raise
    rescue MTik::Error, SystemCallError, IOError => e
      error = e.is_a?(MTik::Error) ? e : ConnectionError.new("#{e.class}: #{e.message}")
      fail_all!(error)
      raise error
    end

    ## Must be called with @lock held.
    def route(sentence)
      if sentence.key?('!fatal')
        route_fatal(sentence)
        return
      end

      tag = sentence['.tag']
      raise ProtocolError, 'Unexpected untagged response received.' unless tag

      req = @requests[tag]
      unless req
        log(:warn) { "Ignoring reply for unknown tag #{tag} from #{@host}" }
        return
      end

      done = sentence.key?('!done')
      @requests.delete(tag) if done
      if req.orphan?
        req.done! if done
        return
      end

      req.reply << sentence
      req.inbox << sentence
      @mailbox << req unless @mailbox.include?(req)
      req.done! if done
    end

    def route_fatal(sentence)
      quit = @requests.each_value.any? { |r| r.command == '/quit' }
      error = FatalError.new(sentence['message'].to_s)
      @requests.each_value do |r|
        next if r.orphan?

        r.reply << sentence
        r.inbox << sentence
        @mailbox << r unless @mailbox.include?(r)
        quit ? r.done! : r.fail!(error)
      end
      @requests.clear
      @broken = error
      close_transport
      raise error unless quit
    end

    ## Run callbacks for the sentences queued for +req+ (current fiber).
    def deliver(req)
      sentences = @lock.synchronize do
        list = req.inbox.dup
        req.inbox.clear
        @mailbox.delete(req)
        list
      end
      sentences.each do |s|
        if s.key?('!done') || s.key?('!fatal') || !req.await_completion
          req.callback(s)
        end
      end
    end

    def deliver_all
      loop do
        req = @lock.synchronize { @mailbox.first }
        break unless req

        deliver(req)
      end
    end

    ## Give up on a request after a per-call deadline: ask the router to
    ## cancel it and drop whatever arrives for it later.
    def abandon(req)
      @lock.synchronize do
        req.orphan!
        @mailbox.delete(req)
        req.fail!(TimeoutError.new('abandoned'))
      end
      return unless connected? && @requests.key?(req.tag)

      cancel = Request.new(true, '/cancel', "=tag=#{req.tag}")
      cancel.orphan!
      cancel.conn(self)
      cancel.send
    rescue MTik::Error
      nil
    end

    def fail_all!(error)
      @lock.synchronize do
        @broken ||= error
        @requests.each_value { |r| r.fail!(error) }
        @requests.clear
        @changed.broadcast
      end
      close_transport
    end

    def close_transport
      t = @transport
      @transport = nil
      t&.close
    end

    def timeout_message
      cmds = @lock.synchronize { @requests.values.map(&:command) }
      "Time-out while awaiting data with #{cmds.size} pending requests: '#{cmds.join("' ,'")}'"
    end

    def check_login_trap!(reply)
      trap = reply.trap
      raise LoginError, "Login failed: #{trap['message'] || 'Unknown error.'}" if trap
    end

    def md5_login(challenge)
      response = Digest::MD5.hexdigest("\x00".b + @pass.b + hex2bin(challenge))
      reply = get_reply('/login', "=name=#{@user}", "=response=00#{response}")
      check_login_trap!(reply)
      raise LoginError, 'Login failed: Unknown response to login.' unless reply.done?
    end

    def load_os_version
      reply = get_reply('/system/resource/getall', '=.proplist=version')
      @os_version = reply.find_sentence('!re')&.fetch('version', nil)
    rescue TimeoutError, ConnectionError
      raise
    rescue MTik::Error
      nil
    end

    def build_words(params, query, proplist)
      words = []
      params&.each { |k, v| words << "=#{safe_key(k)}=#{v}" }
      case query
      when nil then nil
      when Hash then query.each { |k, v| words << "?#{safe_key(k)}=#{v}" }
      when Array
        query.each do |q|
          q = q.to_s
          raise ArgumentError, "query words must start with '?': #{q.inspect}" unless q.start_with?('?')

          words << q
        end
      else raise ArgumentError, 'query must be a Hash or an Array of "?..." words'
      end
      words << "=.proplist=#{Array(proplist).map { |p| safe_key(p) }.join(',')}" if proplist
      words
    end

    SAFE_KEY = /\A[.]?[A-Za-z0-9][A-Za-z0-9._-]*\z/

    def safe_key(key)
      key = key.to_s
      raise ArgumentError, "invalid API parameter name: #{key.inspect}" unless SAFE_KEY.match?(key)

      key
    end

    def normalize_encoding(enc)
      case enc
      when nil, false, :binary, :raw, 'binary', 'raw' then nil
      else Encoding.find(enc.to_s)
      end
    end

    def build_decoder
      enc = @encoding
      case enc
      when nil then nil
      when Encoding::UTF_8 then ->(v) { v.force_encoding(Encoding::UTF_8).scrub }
      else ->(v) { v.force_encoding(enc).encode(Encoding::UTF_8, invalid: :replace, undef: :replace) }
      end
    end

    def debug_sentence(dir, sentence)
      return unless MTik.debug || MTik.verbose || @logger&.debug?

      words = sentence.is_a?(Hash) ? sentence.map { |k, v| v.nil? ? k : "=#{k}=#{v}" } : sentence
      lines = words.map { |w| SENSITIVE_WORD.match?(w) ? w.sub(/\A(=\w+=).*/m, '\1[FILTERED]') : w }
      text = lines.map { |w| "#{dir} '#{w}'" }.join("\n")
      if MTik.debug || MTik.verbose
        warn("#{text}\n#{dir} END-OF-SENTENCE\n\n")
      else
        log(:debug) { "#{@host}: #{text}" }
      end
    end

    def log(level, &block)
      logger = @logger || MTik.logger
      logger&.public_send(level, &block)
    end
  end
end
