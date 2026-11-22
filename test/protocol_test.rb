# frozen_string_literal: true

require_relative 'test_helper'

class ProtocolTest < Minitest::Test
  P = MTik::Protocol

  def decode_all(bytes, byte_by_byte: false)
    d = P::Decoder.new(max_word_size: 64 * 1024 * 1024)
    out = []
    if byte_by_byte
      bytes.each_char do |c|
        d << c
        while (s = d.next_sentence) do out << s end
      end
    else
      d << bytes
      while (s = d.next_sentence) do out << s end
    end
    out
  end

  def test_length_prefix_boundaries_round_trip
    [0, 1, 0x7F, 0x80, 0x3FFF, 0x4000, 0x1F_FFFF, 0x20_0000].each do |len|
      word = 'x' * [len, 1].max
      sentence = P.encode_sentence([word, 'y'])
      assert_equal [[word.b, 'y'.b]], decode_all(sentence), "length #{len}"
    end
  end

  def test_length_prefix_bytes_follow_the_spec
    assert_equal "\x7F".b, P.encode_length(0x7F)
    assert_equal "\x80\x80".b, P.encode_length(0x80)
    assert_equal "\xC0\x40\x00".b, P.encode_length(0x4000)
    assert_equal "\xE0\x20\x00\x00".b, P.encode_length(0x20_0000)
    assert_equal "\xF0\x10\x00\x00\x00".b, P.encode_length(0x1000_0000)
  end

  def test_decoder_handles_data_arriving_byte_by_byte
    bytes = P.encode_sentence(['!re', '=name=' + ('a' * 300), '.tag=1']) +
            P.encode_sentence(['!done', '.tag=1'])
    assert_equal 2, decode_all(bytes, byte_by_byte: true).size
  end

  def test_reserved_control_byte_is_a_protocol_error
    d = P::Decoder.new
    d << "\xF8abc".b
    assert_raises(MTik::ProtocolError) { d.next_sentence }
  end

  def test_word_bigger_than_limit_is_rejected_before_buffering
    d = P::Decoder.new(max_word_size: 10)
    d << P.encode_length(1_000_000)
    assert_raises(MTik::ProtocolError) { d.next_sentence }
  end

  def test_empty_word_can_not_be_encoded
    assert_raises(ArgumentError) { P.encode_sentence(['/ip/address/print', '', '/system/reboot']) }
  end

  def test_sentence_to_hash_keeps_multiline_values_and_equal_signs
    h = P.sentence_to_hash(['!re'.b, "=source=:put 1\n:put a=b".b, '=.id=*1'.b, '.tag=7'.b, '=empty='.b])
    assert_equal({ '!re' => nil, 'source' => ":put 1\n:put a=b", '.id' => '*1', '.tag' => '7', 'empty' => '' }, h)
  end

  def test_request_skips_empty_and_tag_args
    req = MTik::Request.new(true, '/ip/address/print', '', nil, '.tag=999', '?address=1.1.1.1', { 'name' => 'x' })
    assert_equal ['/ip/address/print', '?address=1.1.1.1', '=name=x', ".tag=#{req.tag}"], req.to_a
  end

  def test_tags_are_unique_across_threads
    tags = Array.new(8) { Thread.new { Array.new(500) { MTik::Request.next_tag } } }.flat_map(&:value)
    assert_equal tags.size, tags.uniq.size
  end

  def test_version_compare
    assert_equal(-1, MTik.version_compare('4.8', '4.9'))
    assert_equal 0, MTik.version_compare('4.9', '4.9')
    assert_equal 1, MTik.version_compare('7.15.3 (stable)', '6.49')
  end
end
