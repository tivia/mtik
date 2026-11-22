# frozen_string_literal: true

require_relative 'test_helper'

class PoolTest < Minitest::Test
  include RouterHelpers

  def pool_for(r, **opts)
    MTik::Pool.new(host: '127.0.0.1', port: r.port, user: FakeRouter::USER, pass: FakeRouter::PASS,
                   unencrypted_plaintext: true, conn_timeout: 1, cmd_timeout: 1, **opts)
  end

  def test_reuses_connections
    r = router
    pool = pool_for(r, size: 2)
    5.times { pool.with { |c| c.call('/system/resource/getall') } }
    assert_equal 1, r.logins
    assert_equal 1, pool.stats.idle
  ensure
    pool&.shutdown
  end

  def test_threads_share_pool_with_bounded_connections
    r = router.on('/echo') { |p, _c| sleep 0.01; [{ 'v' => p['v'] }] }
    pool = pool_for(r, size: 3)
    results = Array.new(10) { |t| Thread.new { Array.new(5) { |i| pool.with { |c| c.call('/echo', { 'v' => "#{t}-#{i}" }) } } } }.map(&:value)
    assert_equal 50, results.flatten.size
    assert_operator r.logins, :<=, 3
  ensure
    pool&.shutdown
  end

  def test_broken_connection_is_replaced
    r = router
    pool = pool_for(r, size: 1)
    pool.with { |c| c.call('/system/resource/getall') }
    r.kill_clients!
    assert_raises(MTik::ConnectionError) { pool.with { |c| c.call('/system/resource/getall') } }
    pool.with { |c| c.call('/system/resource/getall') }
    assert_equal 2, r.logins
  ensure
    pool&.shutdown
  end

  def test_trap_does_not_discard_connection
    r = router
    pool = pool_for(r, size: 1)
    assert_raises(MTik::TrapError) { pool.with { |c| c.call('/nope') } }
    pool.with { |c| c.call('/system/resource/getall') }
    assert_equal 1, r.logins
  ensure
    pool&.shutdown
  end

  def test_checkout_timeout
    r = router
    pool = pool_for(r, size: 1, checkout_timeout: 0.2)
    holder = Thread.new { pool.with { sleep 1 } }
    sleep 0.1
    assert_raises(MTik::PoolTimeoutError) { pool.with { nil } }
    holder.join
  ensure
    pool&.shutdown
  end

  def test_idle_connections_are_recycled
    r = router
    pool = pool_for(r, size: 1, idle_timeout: 0.1)
    pool.with { |c| c.call('/system/resource/getall') }
    sleep 0.2
    pool.with { |c| c.call('/system/resource/getall') }
    assert_equal 2, r.logins
  ensure
    pool&.shutdown
  end

  def test_circuit_breaker_fails_fast
    port = closed_port
    pool = MTik::Pool.new(host: '127.0.0.1', port: port, conn_timeout: 1,
                          circuit_breaker: { threshold: 2, cooldown: 0.3 })
    2.times { assert_raises(Errno::ECONNREFUSED) { pool.with { nil } } }
    assert_raises(MTik::CircuitOpenError) { pool.with { nil } }
    assert_equal :open, pool.stats.circuit
    sleep 0.35
    assert_raises(Errno::ECONNREFUSED) { pool.with { nil } } # half-open trial
    assert_raises(MTik::CircuitOpenError) { pool.with { nil } }
    assert_equal 0, pool.stats.created
  end

  def test_breaker_closes_after_success
    b = MTik::CircuitBreaker.new('x', threshold: 1, cooldown: 0.05)
    assert_raises(Errno::ECONNREFUSED) { b.call { raise Errno::ECONNREFUSED } }
    assert b.open?
    sleep 0.06
    assert_equal :ok, b.call { :ok }
    assert b.closed?
  end

  def test_breaker_ignores_programming_errors
    b = MTik::CircuitBreaker.new('x', threshold: 1)
    assert_raises(ArgumentError) { b.call { raise ArgumentError } }
    assert b.closed?
  end
end
