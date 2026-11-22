# frozen_string_literal: true

require 'socket'
require 'digest/md5'

## Minimal RouterOS API server speaking the real wire protocol, used by the
## test-suite. Runs in background threads (never inside the reactor under
## test), so it behaves like a separate device.
class FakeRouter
  attr_reader :port, :logins, :received, :connections

  USER = 'api'
  PASS = 's3cret'

  def initialize(mode: :modern, version: '7.15.3 (stable)', password: PASS)
    @mode       = mode
    @version    = version
    @password   = password
    @server     = TCPServer.new('127.0.0.1', 0)
    @port       = @server.addr[1]
    @handlers   = {}
    @logins     = 0
    @received   = Queue.new
    @connections = 0
    @clients    = []
    @lock       = Mutex.new
    @thread     = Thread.new { accept_loop }
    @thread.report_on_exception = false
  end

  ## Register a handler: block receives (params_hash, ctx) and returns an
  ## Array of sentences (Array of words, without tag) to send before !done,
  ## or uses ctx to stream.
  def on(command, &block)
    @handlers[command] = block
    self
  end

  def stop
    @server.close rescue nil
    @lock.synchronize { @clients.each { |c| c.close rescue nil } }
    @thread.kill
  end

  def kill_clients!
    @lock.synchronize { @clients.each { |c| c.close rescue nil } }
  end

  class Ctx
    attr_reader :tag, :canceled

    def initialize(router, client, tag)
      @router = router
      @client = client
      @tag = tag
      @canceled = false
    end

    def cancel! = @canceled = true
    def re(attrs) = @router.write_sentence(@client, ['!re', *attrs.map { |k, v| "=#{k}=#{v}" }, ".tag=#{@tag}"])
    def done(attrs = {}) = @router.write_sentence(@client, ['!done', *attrs.map { |k, v| "=#{k}=#{v}" }, ".tag=#{@tag}"])
    def trap(message, category: nil)
      words = ['!trap', "=message=#{message}"]
      words << "=category=#{category}" if category
      @router.write_sentence(@client, [*words, ".tag=#{@tag}"])
    end
    def raw(bytes) = @router.write_raw(@client, bytes)
    def close = @client.close
  end

  def write_sentence(client, words)
    write_raw(client, MTik::Protocol.encode_sentence(words.map { |w| w.encode('ISO-8859-1', undef: :replace).b }))
  end

  def write_raw(client, bytes)
    @lock.synchronize { client.write(bytes) }
  rescue IOError, SystemCallError
    nil
  end

  private

  def accept_loop
    loop do
      client = @server.accept
      @lock.synchronize do
        @clients << client
        @connections += 1
      end
      t = Thread.new(client) { |c| serve(c) }
      t.report_on_exception = false
    end
  rescue IOError, SystemCallError
    nil
  end

  def serve(client)
    decoder = MTik::Protocol::Decoder.new
    streams = {}
    authed = false
    challenge = nil
    loop do
      data = client.readpartial(4096)
      decoder << data
      while (words = decoder.next_sentence)
        words = words.map { |w| w.dup.force_encoding('ISO-8859-1').encode('UTF-8') } # device charset
        @received << words
        cmd = words.first
        params = {}
        tag = nil
        words.drop(1).each do |w|
          if w.start_with?('.tag=') then tag = w.split('=', 2)[1]
          elsif w.start_with?('=')
            k, v = w[1..].split('=', 2)
            params[k] = v
          elsif w.start_with?('?')
            params[w] = true
          end
        end
        ctx = Ctx.new(self, client, tag)

        case cmd
        when '/login'
          if params.key?('password') && @mode == :modern
            if params['name'] == USER && params['password'] == @password
              authed = true
              @lock.synchronize { @logins += 1 }
              ctx.done
            else
              ctx.trap('invalid user name or password (6)')
              ctx.done
            end
          elsif params.key?('response')
            expected = '00' + Digest::MD5.hexdigest("\x00" + @password + [challenge].pack('H*'))
            if params['name'] == USER && params['response'] == expected
              authed = true
              @lock.synchronize { @logins += 1 }
              ctx.done
            else
              ctx.trap('cannot log in')
              ctx.done
            end
          else
            challenge = '0123456789abcdef0123456789abcdef'
            ctx.done('ret' => challenge)
          end
        when '/quit'
          write_sentence(client, ['!fatal', '=message=session terminated on request'])
          client.close
          return
        when '/cancel'
          target = streams[params['tag']]
          target&.cancel!
          ctx.done
        else
          unless authed
            write_sentence(client, ['!fatal', '=message=not logged in'])
            client.close
            return
          end
          if cmd == '/system/resource/getall'
            ctx.re('version' => @version)
            ctx.done
          elsif (handler = @handlers[cmd])
            streams[tag] = ctx
            Thread.new(handler, params, ctx) do |h, prm, cx|
              Thread.current.report_on_exception = !!ENV['DEBUG_ROUTER']
              result = h.call(prm, cx)
              if result.is_a?(Array)
                result.each { |attrs| cx.re(attrs) }
                cx.done
              end
            end
          else
            ctx.trap('no such command')
            ctx.done
          end
        end
      end
    end
  rescue IOError, SystemCallError, EOFError
    nil
  end
end
