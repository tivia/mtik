# frozen_string_literal: true

require_relative 'test_helper'

begin
  require 'async'
  require 'async/barrier'
rescue LoadError
  warn 'async gem not installed: skipping fiber scheduler tests'
end

class FiberTest < Minitest::Test
  include RouterHelpers

  def setup
    skip 'async gem not installed' unless defined?(Async)
    super
  end

  ## 100 fibers share ONE connection; replies come back out of order and
  ## each fiber must get exactly its own answer.
  def test_many_fibers_multiplex_one_connection
    r = router.on('/echo') do |p, _c|
      sleep(rand * 0.05)
      [{ 'v' => p['v'] }]
    end
    conn = connect(r)
    results = {}
    Sync do
      barrier = Async::Barrier.new
      100.times do |i|
        barrier.async { results[i] = conn.call('/echo', { 'v' => i.to_s }).first['v'] }
      end
      barrier.wait
    end
    assert_equal (0...100).to_h { |i| [i, i.to_s] }, results
    assert_equal 0, conn.outstanding
  ensure
    conn&.close
  end

  ## Waiting on a router must not block the reactor: 30 routers that take
  ## 0.3s each are queried concurrently from a single thread.
  def test_io_does_not_block_the_reactor
    routers = Array.new(30) { router.on('/slow') { |_p, _c| sleep 0.3; [{ 'ok' => '1' }] } }
    t0 = monotonic
    Sync do
      barrier = Async::Barrier.new
      routers.each do |r|
        barrier.async do
          MTik::Connection.open(host: '127.0.0.1', port: r.port, user: FakeRouter::USER, pass: FakeRouter::PASS,
                                unencrypted_plaintext: true) do |c|
            assert_equal [{ 'ok' => '1' }], c.call('/slow')
          end
        end
      end
      barrier.wait
    end
    assert_operator monotonic - t0, :<, 3.0, 'routers were queried sequentially'
  end

  def test_slow_command_does_not_delay_fast_ones_on_same_connection
    r = router
    r.on('/slow') { |_p, _c| sleep 1; [{ 'v' => 'slow' }] }
    r.on('/fast') { |_p, _c| [{ 'v' => 'fast' }] }
    conn = connect(r)
    fast_at = nil
    t0 = monotonic
    Sync do |task|
      slow = task.async { conn.call('/slow') }
      task.async do
        5.times { conn.call('/fast') }
        fast_at = monotonic - t0
      end.wait
      slow.wait
    end
    assert_operator fast_at, :<, 0.5
  ensure
    conn&.close
  end

  def test_task_stop_does_not_corrupt_connection
    r = router
    r.on('/slow') do |_p, ctx|
      sleep 0.05 until ctx.canceled
      ctx.trap('interrupted')
      ctx.done
      nil
    end
    r.on('/fast') { |_p, _c| [{ 'v' => 'ok' }] }
    conn = connect(r)
    Sync do |task|
      t = task.async { conn.call('/slow', timeout: 0.2) rescue :timeout }
      assert_equal :timeout, t.wait
      assert_equal [{ 'v' => 'ok' }], conn.call('/fast')
    end
  ensure
    conn&.close
  end

  def test_pool_under_fibers
    r = router.on('/echo') { |p, _c| sleep 0.02; [{ 'v' => p['v'] }] }
    pool = MTik::Pool.new(host: '127.0.0.1', port: r.port, user: FakeRouter::USER, pass: FakeRouter::PASS,
                          unencrypted_plaintext: true, size: 3)
    Sync do
      barrier = Async::Barrier.new
      50.times { |i| barrier.async { pool.with { |c| c.call('/echo', { 'v' => i.to_s }) } } }
      barrier.wait
    end
    assert_operator r.logins, :<=, 3
    assert_equal 3, pool.stats.created
  ensure
    pool&.shutdown
  end
end
