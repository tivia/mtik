# frozen_string_literal: true

module MTik
  ## A request is an Array of API words: the command followed by its
  ## arguments and a unique ".tag=N" word. Each request gets a tag so many
  ## requests can be in flight on the same connection at the same time
  ## (possibly from different fibers) and replies are routed by tag.
  class Request < Array
    @tag_seq = 0
    @tag_lock = Mutex.new

    ## Thread/fiber safe unique tag generator (the old @@tagspace was not).
    def self.next_tag = @tag_lock.synchronize { (@tag_seq += 1).to_s }

    attr_reader :command, :tag, :await_completion, :reply, :state, :error, :connection

    ## +await_completion+:: true  => callbacks are called once, on '!done';
    ##                      false => callbacks are called for every sentence.
    ## +command+::          e.g. '/interface/getall'
    ## +args+::             words already in API format ("=key=value",
    ##                      "?query", ".id=*1") and/or Hashes
    ##                      ({'name' => 'x'} becomes "=name=x").
    ## +callback+::         block/Proc called with (request, sentence).
    def initialize(await_completion, command, *args, &callback)
      super(&nil)
      @reply            = Reply.new
      @command          = command.to_s
      @await_completion = await_completion
      @state            = :new # :new, :sent, :canceled, :complete
      @connection       = nil
      @error            = nil
      @inbox            = []
      @orphan           = false
      @callbacks        = []

      args.flatten!
      if callback
        @callbacks << callback
      elsif args.last.is_a?(Proc)
        @callbacks << args.pop
      end

      raise ArgumentError, 'command must not be empty' if @command.empty?

      push(@command)
      addargs(*args)
      @tag = self.class.next_tag
      push(".tag=#{@tag}")
    end

    def append_callback(*callbacks, &callback)
      @callbacks.concat(callbacks.flatten)
      @callbacks << callback if callback
      self
    end

    ## Append arguments to a not-yet-sent request.
    def addargs(*args)
      args.each do |arg|
        if arg.is_a?(Hash)
          arg.each do |key, value|
            key = key.to_s
            key = "=#{key}" unless key.start_with?('?', '=', '.')
            addarg("#{key}=#{value}")
          end
        else
          addarg(arg)
        end
      end
      self
    end

    ## Append a single argument. Empty words are skipped (an empty word is
    ## the API end-of-sentence marker and would truncate the request) and
    ## user supplied ".tag=" words are ignored (tags are managed here).
    def addarg(arg)
      return self if arg.nil?

      arg = arg.to_s
      return self if arg.empty? || arg.start_with?('.tag=')

      push(arg)
    end

    def push(*words) = super(*words.map { |w| w.to_s.dup.freeze })
    alias << push

    def done? = @state == :complete
    def sent? = @state == :sent
    def canceled? = @state == :canceled
    def failed? = !@error.nil?

    ## Run every callback with (self, sentence).
    def callback(sentence)
      case @callbacks.length
      when 0 then nil
      when 1 then @callbacks[0].call(self, sentence)
      else @callbacks.map { |cb| cb.call(self, sentence) }
      end
    end

    ## Associate this request with a connection (once).
    def conn(connection)
      raise ArgumentError, "expected MTik::Connection, got #{connection.class}" unless connection.is_a?(Connection)
      raise Error, 'MTik::Request is already associated with an MTik::Connection object.' if @connection

      @connection = connection
    end

    ## Binary encoding of this request (charset conversion is done by the
    ## connection, see Connection#encode_words).
    def request = Protocol.encode_sentence(@connection ? @connection.encode_words(self) : map(&:b))

    ## Send over the associated connection.
    def send
      raise Error, 'MTik::Request#send called before being associated with a connection.' unless @connection

      @state = :sent
      @connection.xmit(self)
    end

    ## Cancel a sent request (sends '/cancel =tag=N'). The callback, if any,
    ## receives the reply of the /cancel command.
    def cancel(&callback) = do_cancel(true, &callback)
    def cancel_each(&callback) = do_cancel(false, &callback)

    ## Called by the parser when '!done' arrives.
    def done!
      @state = :complete
      true
    end

    def inspect = "#<MTik::Request tag=#{@tag} command=#{@command.inspect} state=#{@state}#{" error=#{@error.class}" if @error}>"

    # -- internal API used by MTik::Connection ------------------------------

    def inbox = @inbox # :nodoc:
    def orphan? = @orphan # :nodoc:

    def orphan! # :nodoc:
      @orphan = true
      @inbox.clear
    end

    def fail!(error) # :nodoc:
      @error ||= error
      @state = :complete
    end

    ## Legacy helpers kept for compatibility.
    def self.bytepack(num, size)
      num = num.abs
      bytes = Array.new(size) { |i| (num >> (8 * (size - 1 - i))) & 0xFF }
      raise RangeError, "Number #{num} is too large to fit in #{size} bytes." if (num >> (8 * size)).positive?

      bytes.pack('C*')
    end

    def self.to_tikword(str) = Protocol.encode_word(str.to_s)

    private

    def do_cancel(await, &callback)
      raise Error, "MTik::Request#cancel called with state '#{@state}' (should only call when state is :sent)" unless sent?

      req = @connection.send_request(await, '/cancel', "=tag=#{@tag}", &callback)
      @state = :canceled
      req
    end
  end
end
