# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'mtik'
require 'minitest/autorun'
require_relative 'support/fake_router'

module RouterHelpers
  def setup
    super
    @routers = []
  end

  def teardown
    @routers.each(&:stop)
    super
  end

  def router(**opts)
    FakeRouter.new(**opts).tap { |r| @routers << r }
  end

  def connect(router, **opts)
    MTik::Connection.new(host: '127.0.0.1', port: router.port, user: FakeRouter::USER,
                         pass: FakeRouter::PASS, unencrypted_plaintext: true,
                         conn_timeout: 2, cmd_timeout: 2, **opts)
  end

  def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  ## A local port with nothing listening.
  def closed_port
    s = TCPServer.new('127.0.0.1', 0)
    port = s.addr[1]
    s.close
    port
  end
end
