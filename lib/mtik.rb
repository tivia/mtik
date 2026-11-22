# frozen_string_literal: true

############################################################################
## A Ruby library implementing the Ruby MikroTik API
############################################################################
## Author::    Aaron D. Gifford - http://www.aarongifford.com/
## Copyright:: Copyright (c) 2009-2011, InfoWest, Inc.
## License::   BSD license
##
## Redistribution and use in source and binary forms, with or without
## modification, are permitted provided that the following conditions
## are met:
## 1. Redistributions of source code must retain the above copyright
##    notice, the above list of authors and contributors, this list of
##    conditions and the following disclaimer.
## 2. Redistributions in binary form must reproduce the above copyright
##    notice, this list of conditions and the following disclaimer in the
##    documentation and/or other materials provided with the distribution.
## 3. Neither the name of the author(s) or copyright holder(s) nor the
##    names of any contributors may be used to endorse or promote products
##    derived from this software without specific prior written permission.
##
## THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDER(S), AUTHOR(S) AND
## CONTRIBUTORS ``AS IS'' AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING,
## INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY
## AND FITNESS FOR A PARTICULAR PURPOSE ARE DISCLAIMED.  IN NO EVENT SHALL
## IN NO EVENT SHALL THE COPYRIGHT HOLDER(S), AUTHOR(S), OR CONTRIBUTORS BE
## LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
## DCONSEQUENTIAL AMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
## SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
## INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
## CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
## ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF
## THE POSSIBILITY OF SUCH DAMAGE.
############################################################################
# encoding: ASCII-8BIT
## 5.x: rewritten for Ruby 3.3+/4.x, Fiber::Scheduler aware, by Tivia.

require 'logger'

## MTik implements the MikroTik RouterOS API.
##
## Quick start:
##
##   MTik::Connection.open(host: '10.0.0.1', user: 'api', pass: 's3cret',
##                         unencrypted_plaintext: true) do |conn|
##     conn.call('/ppp/active/print', proplist: %w[name address])
##   end
module MTik
  ## Default MikroTik RouterOS API TCP port:
  PORT = 8728
  ## Default MikroTik RouterOS API-SSL TCP port:
  PORT_SSL = 8729
  ## Default username/password:
  USER = 'admin'
  PASS = ''
  ## Seconds allowed to resolve + connect + TLS handshake:
  CONN_TIMEOUT = 60
  ## Max seconds without receiving data while a reply is expected:
  CMD_TIMEOUT  = 60
  ## Maximum number of replies before MTik.command auto-cancels a command:
  MAXREPLIES   = 1000
  ## SSL is disabled by default
  USE_SSL = false

  class << self
    attr_accessor :verbose, :debug
    ## Optional Logger (nil = silent). Passwords are never logged.
    attr_accessor :logger
  end
  @verbose = false
  @debug   = false
  @logger  = nil

  ## Compare RouterOS version strings: -1, 0 or 1.
  def self.version_compare(a, b)
    sep = /(?:\.|rc|beta|alpha|\s)/
    x = a.to_s.split(sep).map(&:to_i)
    y = b.to_s.split(sep).map(&:to_i)
    x.zip(y).each do |i, j|
      return -1 if j && i < j
      return 1 if j.nil? || i > j
    end
    x.size <=> y.size
  end

  ## Instantiate, connect, run one or more commands, close and return the
  ## replies (one MTik::Reply per command).
  ##
  ## +:command+ may be a String, an Array (command + args) or an Array of
  ## Arrays. +:limit+ caps the number of '!re' replies per command (commands
  ## that never finish are canceled after +limit+ replies; nil = MAXREPLIES,
  ## <= 0 = no limit). '/tool/fetch' is canceled when it finishes.
  def self.command(args)
    args = args.transform_keys(&:to_sym)
    cmd = args[:command]
    limit = args[:limit]
    cmd = [[cmd]] if cmd.is_a?(String)
    cmd = [cmd] if cmd.is_a?(Array) && !cmd[0].is_a?(Array)
    conn_args = args.except(:command, :limit).compact
    replies = []

    Connection.open(**conn_args) do |tk|
      cmd.each_with_index do |c, i|
        count = 0
        tk.send_request(false, c[0], c[1..]) do |req, sentence|
          count += 1
          if c[0] == '/tool/fetch'
            req.cancel if sentence['status'] == 'finished' && req.sent?
          elsif req.sent? && (limit.nil? ? count >= MAXREPLIES : limit.positive? && count >= limit)
            req.cancel
          end
          replies[i] = req.reply if sentence.key?('!done')
        end
      end
      tk.wait_all
      tk.quit
    end
    replies
  end

  ## Interactive client reading commands from STDIN (used by bin/tikcli).
  def self.interactive_client(host, user, pass)
    old_verbose = verbose
    self.verbose = true
    begin
      tk = Connection.new(host: host, user: user, pass: pass, unencrypted_plaintext: true)
    rescue MTik::Error, SystemCallError, SocketError => e
      print "=== LOGIN ERROR: #{e.message}\n"
      exit
    end

    loop do
      print "\nCommand (/quit to end): "
      line = $stdin.gets or break
      cmd = line.strip
      maxreply = 0
      if (m = /^(\d+):/.match(cmd))
        maxreply = m[1].to_i
        cmd = cmd.sub(/^\d+:/, '')
      end
      args = cmd.split(/\s+/)
      cmd  = args.shift
      next if cmd.nil? || cmd.empty?
      break if cmd == '/quit'

      unless %r{\A(?:/[a-zA-Z0-9-]+)+\z}.match?(cmd)
        print "=== INVALID COMMAND: #{cmd}\n"
        next
      end
      begin
        count = 0
        req = tk.send_request(false, cmd, args) do |r, sentence|
          if sentence.key?('!trap')
            print "=== TRAP: '#{sentence['message'] || 'UNKNOWN'}'\n\n"
          elsif sentence.key?('!re')
            count += 1
            r.cancel if r.sent? && ((cmd == '/tool/fetch' && sentence['status'] == 'finished') ||
                                    (maxreply.positive? && count == maxreply))
          end
        end
        tk.wait_for_request(req)
      rescue MTik::Error => e
        print "=== ERROR: #{e.message}\n"
      end
      next if tk.connected?

      begin
        tk.login
      rescue MTik::Error, SystemCallError => e
        print "=== LOGIN ERROR: #{e.message}\n"
        exit
      end
    end

    tk.quit
    print "=== SESSION TERMINATED ===\n\n"
  ensure
    self.verbose = old_verbose
  end
end

require_relative 'mtik/version'
require_relative 'mtik/errors'
require_relative 'mtik/protocol'
require_relative 'mtik/transport'
require_relative 'mtik/reply'
require_relative 'mtik/request'
require_relative 'mtik/connection'
require_relative 'mtik/circuit_breaker'
require_relative 'mtik/pool'
