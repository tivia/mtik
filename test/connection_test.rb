# frozen_string_literal: true

require 'minitest/autorun'
require 'mtik'

class ConnectionTest < Minitest::Test
  ## The GC also closes a dropped socket: with it off, only the gem can close one
  def setup
    GC.disable
    @open_before = open_sockets
  end

  def teardown
    GC.enable
  end

  def test_closes_the_socket_when_the_device_does_not_accept_within_conn_timeout
    with_unresponsive_device do |port|
      error = assert_raises(Errno::ETIMEDOUT) { connect(port) }

      assert_equal 'Connection timed out', error.message
      assert_empty open_sockets - @open_before
    end
  end

  def test_closes_the_socket_when_the_device_refuses_the_connection
    port = TCPServer.open('127.0.0.1', 0) { |server| server.addr[1] }
    error = assert_raises(Errno::ECONNREFUSED) { connect(port) }

    assert_equal 'Connection refused - send(2)', error.message
    assert_empty open_sockets - @open_before
  end

  private

  def connect(port)
    MTik::Connection.new(host: '127.0.0.1', port: port, unecrypted_plaintext: true, conn_timeout: 0.2)
  end

  ## The gem is the only one here to use a plain Socket: the test itself uses TCPServer and TCPSocket
  def open_sockets
    ObjectSpace.each_object(Socket).reject(&:closed?)
  end

  ## Linux drops new connections while the accept queue is full, as a frozen device does
  def with_unresponsive_device
    server = TCPServer.new('127.0.0.1', 0)
    server.listen(0)
    port = server.addr[1]
    queued = TCPSocket.new('127.0.0.1', port)
    yield port
  ensure
    queued&.close
    server&.close
  end
end
