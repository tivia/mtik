# frozen_string_literal: true

## Query many routers concurrently from a single thread.
##   ruby examples/async_many_routers.rb user pass 10.0.0.1 10.0.0.2 ...
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'mtik'
require 'async'
require 'async/barrier'

user, pass, *hosts = ARGV
Sync do
  barrier = Async::Barrier.new
  hosts.each do |host|
    barrier.async do
      MTik::Connection.open(host: host, user: user, pass: pass, unencrypted_plaintext: true,
                            conn_timeout: 5, cmd_timeout: 15) do |conn|
        active = conn.call_ret('/ppp/active/print', { 'count-only' => '' })
        puts "#{host}: RouterOS #{conn.os_version}, #{active} PPPoE online"
      end
    rescue MTik::Error, SystemCallError, SocketError => e
      puts "#{host}: #{e.class}: #{e.message}"
    end
  end
  barrier.wait
end
