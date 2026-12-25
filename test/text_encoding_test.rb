# frozen_string_literal: true

require 'minitest/autorun'
require 'digest/md5'
require 'socket'
require 'mtik'

## Intent (MIA-851): the device only takes ISO-8859-1, so text it cannot hold has to fail with an
## error of the gem that names the field, sends nothing and leaves the connection usable
class TextEncodingTest < Minitest::Test
  CHALLENGE = 'e1c2a9f04b7d8e3356af10bc92d4e871'

  ## Answers as a device does and keeps every sentence it receives, byte for byte
  class Device
    attr_reader :port, :sentences

    def initialize
      @server = TCPServer.new('127.0.0.1', 0)
      @port = @server.addr[1]
      @sentences = Queue.new
      @thread = Thread.new { serve(@server.accept) }
    end

    def close
      @thread.kill.join
      @client&.close
      @server.close
    end

    private

    def serve(client)
      @client = client
      loop do
        words = read_sentence
        @sentences << words
        answer(words)
      end
    rescue IOError, SystemCallError
      nil
    end

    def read_sentence
      words = []
      until (length = @client.readbyte).zero?
        length = ((length & 0x3f) << 8) | @client.readbyte if length >= 0x80
        words << @client.read(length)
      end
      words
    end

    ## A /login with no password is the pre-6.43 one, which is answered with a challenge
    def answer(words)
      reply = ['!done', words.last]
      reply.insert(1, "=ret=#{CHALLENGE}") if words.size == 2 && words.first == '/login'
      @client.write(reply.map { |word| word.bytesize.chr + word }.join.b + "\x00".b)
    end
  end

  def setup
    @device = Device.new
  end

  def teardown
    @connection&.close
    @device.close
  end

  {
    'en dash' => ['=name', 'Plano 100M – Fibra', 'name', '–', 'U+2013'],
    'euro sign' => ['=password', 'Segredo€2024', 'password', '€', 'U+20AC'],
    'curly quote' => ['=comment', '“Torre Norte”', 'comment', '“', 'U+201C'],
    'emoji' => ['=comment', "Torre Norte \u{1F600}", 'comment', "\u{1F600}", 'U+1F600'],
    'query word' => ['?name', 'João – casa', 'name', '–', 'U+2013']
  }.each do |label, (key, value, field, character, codepoint)|
    define_method("test_#{label.tr(' ', '_')}_raises_and_sends_nothing") do
      error = assert_nothing_sent { connection.get_reply('/ppp/secret/add', "#{key}=#{value}") }

      assert_equal field, error.field
      assert_equal character, error.character
      assert_equal "field '#{field}': character #{codepoint} does not exist in ISO-8859-1", error.message
      assert_value_not_exposed error, value
    end
  end

  def test_invalid_utf_8_byte_raises_and_sends_nothing
    value = "Jo\xE3o Pereira"
    error = assert_nothing_sent { connection.get_reply('/ppp/secret/add', "=name=#{value}") }

    assert_equal 'name', error.field
    assert_nil error.character
    assert_equal "field 'name': byte 0xE3 is not valid UTF-8", error.message
    assert_value_not_exposed error, value
  end

  def test_invalid_utf_8_byte_in_a_hash_argument_raises_and_sends_nothing
    error = assert_nothing_sent do
      connection.get_reply('/ppp/secret/add', { 'name' => 'joao.pereira', 'password' => "s\xE9nha-9931" })
    end

    assert_equal 'password', error.field
    assert_value_not_exposed error, "s\xE9nha-9931"
  end

  def test_invalid_utf_8_byte_in_a_hash_key_raises_without_a_field
    error = assert_nothing_sent { connection.get_reply('/ppp/secret/add', { "n\xE3me" => 'joao' }) }

    assert_nil error.field
    assert_equal 'byte 0xE3 is not valid UTF-8', error.message
  end

  ## A word with no '=' prefix may be the value itself, so it is never named as the field
  def test_a_bare_word_is_never_reported_as_the_field
    error = assert_nothing_sent { connection.get_reply('/ppp/secret/add', 'Segredo2024=€') }

    assert_nil error.field
    assert_equal 'character U+20AC does not exist in ISO-8859-1', error.message
  end

  def test_adding_an_argument_to_a_request_raises_the_same_error
    request = MTik::Request.new(true, '/ppp/secret/add')

    error = assert_raises(MTik::UnsupportedTextError) { request.addarg("=name=Jo\xE3o") }

    assert_equal 'name', error.field
    assert_kind_of MTik::Error, error
  end

  def test_decomposed_accents_are_composed_before_being_sent
    connection.get_reply('/ppp/secret/add', "=name=Joa\u0303o Conceic\u0327a\u0303o")

    assert_equal "=name=Jo\xE3o Concei\xE7\xE3o".b, @device.sentences.pop[1]
  end

  def test_unsupported_login_password_never_opens_the_connection
    [true, false].each do |plaintext|
      server = TCPServer.new('127.0.0.1', 0)

      error = assert_raises(MTik::UnsupportedTextError) do
        connect(server.addr[1], pass: 'Segredo€2024', unecrypted_plaintext: plaintext)
      end

      assert_equal 'password', error.field
      assert_equal :wait_readable, server.accept_nonblock(exception: false)
    ensure
      server&.close
    end
  end

  def test_unsupported_login_user_is_reported_as_name
    error = assert_raises(MTik::UnsupportedTextError) do
      connect(@device.port, user: "api–mikweb", unecrypted_plaintext: true)
    end

    assert_equal 'name', error.field
  end

  ## The challenge login hashes the password, which has to use the bytes the device stores
  def test_challenge_login_hashes_an_accented_password_as_iso_8859_1
    @connection = connect(@device.port, pass: "Joa\u0303o@2024", unecrypted_plaintext: false)

    @device.sentences.pop
    response = @device.sentences.pop[2]
    challenge = [CHALLENGE].pack('H*')
    assert_equal "=response=00#{Digest::MD5.hexdigest("\x00Jo\xE3o@2024".b + challenge)}", response
  end

  private

  def connect(port, **options)
    MTik::Connection.new(host: '127.0.0.1', port: port, conn_timeout: 2, cmd_timeout: 2, **options)
  end

  ## Logged in, with the login sentences already taken out of the device's record
  def connection
    @connection ||= connect(@device.port, unecrypted_plaintext: true).tap do
      2.times { @device.sentences.pop }
    end
  end

  ## The next command is the first thing the device gets: TCP keeps the order, so any byte
  ## sent by the failed one would arrive before it
  def assert_nothing_sent
    connection
    error = assert_raises(MTik::UnsupportedTextError) { yield }

    assert_kind_of MTik::Error, error
    assert_empty connection.requests
    connection.get_reply('/system/identity/getall')
    assert_equal '/system/identity/getall', @device.sentences.pop.first
    error
  end

  ## Passwords go through here: not even the cause may carry the value into a log
  def assert_value_not_exposed(error, value)
    assert_nil error.cause
    refute_includes error.full_message.b, value.b
    refute_includes error.inspect.b, value.b
  end
end
