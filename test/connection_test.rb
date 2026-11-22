# frozen_string_literal: true

require_relative 'test_helper'
require 'stringio'

class ConnectionTest < Minitest::Test
  include RouterHelpers

  def test_modern_login_and_version
    r = router
    conn = connect(r)
    assert conn.connected?
    assert_equal '7.15.3 (stable)', conn.os_version
    assert_equal 7, conn.os_major
    assert_equal 1, r.logins
  ensure
    conn&.close
  end

  def test_legacy_md5_login
    r = router(mode: :legacy, version: '6.40.1')
    conn = connect(r, unencrypted_plaintext: false)
    assert_equal '6.40.1', conn.os_version
  ensure
    conn&.close
  end

  def test_wrong_password_raises_login_error_compatible_message
    r = router
    err = assert_raises(MTik::LoginError) { connect(r, pass: 'wrong') }
    assert_match(/\ALogin failed: invalid user name or password/, err.message)
    assert_kind_of MTik::Error, err
  end

  def test_get_reply_classic_api_with_trap_in_reply
    r = router.on('/ip/address/getall') { |_p, _c| [{ 'address' => '10.0.0.1/24' }, { 'address' => '10.0.1.1/24' }] }
    conn = connect(r)
    reply = conn.get_reply('/ip/address/getall')
    assert_kind_of MTik::Reply, reply
    assert_equal ['10.0.0.1/24', '10.0.1.1/24'], reply.find_sentences('!re').map { |s| s['address'] }
    assert reply.done?

    trap = conn.get_reply('/does/not/exist')
    assert_equal 'no such command', trap.find_sentence('!trap')['message']
    assert_raises(MTik::TrapError) { conn.get_reply!('/does/not/exist') }
  ensure
    conn&.close
  end

  def test_call_builds_safe_words
    r = router.on('/ppp/secret/print') do |params, _c|
      [{ 'name' => params.keys.grep(/\A\?/).join(','), 'pl' => params['.proplist'] }]
    end
    conn = connect(r)
    rows = conn.call('/ppp/secret/print', query: { name: 'joão=x' }, proplist: %w[.id name])
    assert_equal [{ 'name' => '?name=joão=x', 'pl' => '.id,name' }], rows
    assert_raises(ArgumentError) { conn.call('/ppp/secret/set', { 'name=x' => 'y' }) }
    assert_raises(ArgumentError) { conn.call('/x', nil, query: ['=not-a-query']) }
  ensure
    conn&.close
  end

  def test_latin1_round_trip_and_unmappable_chars
    r = router.on('/echo') { |p, _c| [{ 'v' => p['v'] }] }
    conn = connect(r)
    assert_equal 'Conexão', conn.call('/echo', { 'v' => 'Conexão' }).first['v']
    assert_equal 'a?b', conn.call('/echo', { 'v' => "a\u{1F600}b" }).first['v']
  ensure
    conn&.close
  end

  def test_callbacks_can_issue_commands_on_the_same_connection
    r = router
    r.on('/system/script/getall') { |_p, _c| [{ '.id' => '*1', 'name' => 'a' }, { '.id' => '*2', 'name' => 'b' }] }
    r.on('/system/script/run') { |p, _c| [{ 'ran' => p['.id'] }] }
    conn = connect(r)
    ran = []
    conn.get_reply_each('/system/script/getall') do |_req, s|
      next unless s.key?('!re')

      ran << conn.get_reply('/system/script/run', "=.id=#{s['.id']}").find_sentence('!re')['ran']
    end
    assert_equal ['*1', '*2'], ran
  ensure
    conn&.close
  end

  def test_break_inside_callback_leaves_connection_consistent
    r = router
    r.on('/system/script/getall') { |_p, _c| Array.new(50) { |i| { 'name' => "s#{i}" } } }
    conn = connect(r)
    conn.get_reply_each('/system/script/getall') { |_r, s| break if s['name'] == 's3' }
    assert_equal '7.15.3 (stable)', conn.call('/system/resource/getall').first['version']
    assert conn.connected?
  ensure
    conn&.close
  end

  def test_stream_and_cancel
    r = router.on('/interface/monitor-traffic') do |_p, ctx|
      i = 0
      until ctx.canceled
        ctx.re('rx-bits-per-second' => (i += 1).to_s)
        sleep 0.01
      end
      ctx.trap('interrupted', category: 2)
      ctx.done
      nil
    end
    conn = connect(r)
    seen = []
    conn.stream('/interface/monitor-traffic', { 'interface' => 'ether1' }) do |row|
      seen << row['rx-bits-per-second'].to_i
      :stop if seen.size == 5
    end
    assert_equal [1, 2, 3, 4, 5], seen.first(5)
    assert conn.connected?
    assert_equal 0, conn.outstanding
    assert_equal '7.15.3 (stable)', conn.call('/system/resource/getall').first['version']
  ensure
    conn&.close
  end

  def test_legacy_event_loop_api
    r = router.on('/a') { |_p, _c| [{ 'n' => '1' }] }.on('/b') { |_p, _c| [{ 'n' => '2' }] }
    conn = connect(r)
    got = []
    conn.request('/a') { |req, _s| got << req.reply.find_sentence('!re')['n'] }
    conn.request_each('/b') { |_req, s| got << s['n'] if s.key?('!re') }
    conn.wait_all
    assert_equal %w[1 2], got.sort
  ensure
    conn&.close
  end

  def test_mtik_command_helper_with_limit
    r = router.on('/tick') do |_p, ctx|
      ctx.re('n' => 'x') until ctx.canceled || (sleep(0.005) && false)
      ctx.trap('interrupted')
      ctx.done
      nil
    end
    replies = MTik.command(host: '127.0.0.1', port: r.port, user: FakeRouter::USER, pass: FakeRouter::PASS,
                           unencrypted_plaintext: true, command: ['/tick'], limit: 3)
    assert_operator replies[0].find_sentences('!re').size, :>=, 3
  end

  def test_idle_timeout_fails_every_pending_request_and_closes
    r = router.on('/slow') { |_p, _c| sleep 5; [] }
    conn = connect(r, cmd_timeout: 0.3)
    other = conn.request('/slow')
    err = assert_raises(MTik::TimeoutError) { conn.get_reply('/slow') }
    assert_match(/Time-out while awaiting data with 2 pending requests/, err.message)
    refute conn.connected?
    assert other.failed?
    assert_raises(MTik::ConnectionError) { conn.get_reply('/x') }
  end

  def test_per_call_deadline_keeps_connection_usable
    r = router.on('/slow') do |_p, ctx|
      sleep 0.05 until ctx.canceled
      ctx.trap('interrupted')
      ctx.done
      nil
    end
    r.on('/fast') { |_p, _c| [{ 'ok' => 'yes' }] }
    conn = connect(r, cmd_timeout: 5)
    t0 = monotonic
    assert_raises(MTik::TimeoutError) { conn.call('/slow', timeout: 0.3) }
    assert_in_delta 0.3, monotonic - t0, 0.25
    assert conn.connected?
    assert_equal [{ 'ok' => 'yes' }], conn.call('/fast')
  ensure
    conn&.close
  end

  def test_fatal_from_device
    r = router.on('/boom') do |_p, ctx|
      ctx.raw(MTik::Protocol.encode_sentence(['!fatal', '=message=too many sessions']))
      ctx.close
      nil
    end
    conn = connect(r)
    err = assert_raises(MTik::FatalError) { conn.get_reply('/boom') }
    assert_equal 'too many sessions', err.message
    refute conn.connected?
  end

  def test_connection_reset_mid_reply
    r = router.on('/half') do |_p, ctx|
      ctx.raw("\x10!re".b) # word announces 16 bytes but only 3 arrive
      sleep 0.05
      ctx.close
      nil
    end
    conn = connect(r)
    err = assert_raises(MTik::ConnectionError) { conn.get_reply('/half') }
    assert_match(/closed|reset/i, err.message)
    refute conn.connected?
  end

  def test_reconnect_after_failure
    r = router
    conn = connect(r)
    r.kill_clients!
    assert_raises(MTik::ConnectionError) { conn.get_reply('/system/resource/getall') }
    conn.login
    assert conn.connected?
    assert_equal 2, r.logins
  ensure
    conn&.close
  end

  def test_connect_errors_keep_errno_classes
    assert_raises(Errno::ECONNREFUSED) do
      MTik::Connection.new(host: '127.0.0.1', port: closed_port, conn_timeout: 1)
    end
    assert_raises(SocketError) do
      MTik::Connection.new(host: 'does-not-exist.invalid', conn_timeout: 1)
    end
  end

  def test_quit
    r = router
    conn = connect(r)
    conn.quit
    refute conn.connected?
  end

  def test_password_never_leaks
    r = router
    conn = connect(r)
    refute_includes conn.inspect, FakeRouter::PASS
    out = StringIO.new
    old = $stderr
    $stderr = out
    MTik.debug = true
    connect(r).close
  ensure
    MTik.debug = false
    $stderr = old if old
    conn&.close
    refute_includes out.string, FakeRouter::PASS if out
    assert_includes out.string, '=password=[FILTERED]' if out
  end

  def test_lazy_version
    r = router
    conn = connect(r, fetch_version: false)
    assert_equal 1, r.received.size # only /login
    assert_equal '7.15.3 (stable)', conn.os_version
  ensure
    conn&.close
  end
end
