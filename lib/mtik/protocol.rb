# frozen_string_literal: true

module MTik
  ## Pure (IO free) implementation of the RouterOS API wire format.
  ##
  ## A *word* is a length-prefixed byte string, a *sentence* is a list of
  ## words terminated by an empty word. See
  ## https://help.mikrotik.com/docs/display/ROS/API
  module Protocol
    BINARY = Encoding::BINARY
    EMPTY  = String.new('', encoding: BINARY).freeze
    TERMINATOR = "\x00".b.freeze

    ## Hard upper bound accepted by the wire format (0xF0 + 4 bytes).
    MAX_WORD_SIZE = 0xFFFF_FFFF

    module_function

    ## Encode the length prefix of a word.
    def encode_length(len)
      if len < 0x80
        [len].pack('C')
      elsif len < 0x4000
        [len | 0x8000].pack('n')
      elsif len < 0x20_0000
        v = len | 0xC0_0000
        [(v >> 16) & 0xFF, (v >> 8) & 0xFF, v & 0xFF].pack('C3')
      elsif len < 0x1000_0000
        [len | 0xE000_0000].pack('N')
      elsif len <= MAX_WORD_SIZE
        [0xF0, len].pack('CN')
      else
        raise ArgumentError, "word too long to be encoded (#{len} bytes)"
      end
    end

    ## Encode a single (binary) word.
    def encode_word(word)
      word = word.b
      encode_length(word.bytesize) << word
    end

    ## Encode a full sentence. +words+ must already be transcoded to the
    ## device charset. Empty words are refused: an empty word is the
    ## end-of-sentence marker, so accepting one would let a caller (or an
    ## attacker controlling a parameter) terminate the sentence early and
    ## smuggle a second command in the same write.
    def encode_sentence(words)
      raise ArgumentError, 'empty sentence' if words.empty?

      out = String.new(capacity: 256, encoding: BINARY)
      words.each do |w|
        raise ArgumentError, 'API words must not be empty' if w.nil? || w.empty?

        out << encode_word(w)
      end
      out << TERMINATOR
    end

    ## Turn the list of words of a received sentence into a Hash, the same
    ## shape the classic MTik API always returned:
    ##   ['!re', '=name=foo', '.tag=3'] => {'!re'=>nil, 'name'=>'foo', '.tag'=>'3'}
    ## Values are converted by +decode+ (a callable) when given.
    def sentence_to_hash(words, decode = nil)
      sentence = {}
      words.each do |word|
        if word.getbyte(0) == 61 # '='
          idx = word.index('=', 1)
          if idx
            key   = word.byteslice(1, idx - 1)
            value = word.byteslice(idx + 1, word.bytesize - idx - 1)
          else
            key   = word.byteslice(1, word.bytesize - 1)
            value = EMPTY.dup
          end
        elsif (idx = word.index('='))
          key   = word.byteslice(0, idx)
          value = word.byteslice(idx + 1, word.bytesize - idx - 1)
        else
          key   = word
          value = nil
        end
        key = -(key.force_encoding(Encoding::UTF_8).scrub)
        sentence[key] = value && decode ? decode.call(value) : value
      end
      sentence
    end

    ## Incremental decoder. Feed it raw bytes with #<< and pull complete
    ## sentences (Array of binary words) with #next_sentence. It never
    ## copies the whole buffer per word (the old implementation did
    ## +@data[0, n] = ''+ for each word, which is O(n^2) on large replies).
    class Decoder
      COMPACT_THRESHOLD = 64 * 1024

      attr_reader :max_word_size

      def initialize(max_word_size: 16 * 1024 * 1024)
        @max_word_size = max_word_size
        @buffer = String.new(capacity: 16 * 1024, encoding: BINARY)
        @pos    = 0
        @words  = []
      end

      def <<(data)
        @buffer << data.b
        self
      end

      ## Bytes received but not yet consumed (or a partial sentence).
      def pending?
        @buffer.bytesize > @pos || !@words.empty?
      end

      def buffered_bytes
        @buffer.bytesize - @pos
      end

      def reset
        @buffer.clear
        @pos = 0
        @words.clear
      end

      ## Returns the next complete sentence or nil when more data is needed.
      def next_sentence
        while (word = next_word)
          if word.empty?
            next if @words.empty? # tolerate stray terminators

            sentence = @words
            @words = []
            return sentence
          end
          @words << word
        end
        nil
      end

      private

      def next_word
        avail = @buffer.bytesize - @pos
        return nil if avail < 1

        b0 = @buffer.getbyte(@pos)
        if b0 < 0x80
          header = 1
          len    = b0
        elsif b0 < 0xC0
          header = 2
          return nil if avail < header

          len = ((b0 & 0x3F) << 8) | @buffer.getbyte(@pos + 1)
        elsif b0 < 0xE0
          header = 3
          return nil if avail < header

          len = ((b0 & 0x1F) << 16) | (@buffer.getbyte(@pos + 1) << 8) | @buffer.getbyte(@pos + 2)
        elsif b0 < 0xF0
          header = 4
          return nil if avail < header

          len = ((b0 & 0x0F) << 24) | (@buffer.getbyte(@pos + 1) << 16) |
                (@buffer.getbyte(@pos + 2) << 8) | @buffer.getbyte(@pos + 3)
        elsif b0 == 0xF0
          header = 5
          return nil if avail < header

          len = @buffer.byteslice(@pos + 1, 4).unpack1('N')
        else
          raise ProtocolError, format('Invalid word length prefix 0x%02x (reserved control byte)', b0)
        end

        if len > @max_word_size
          raise ProtocolError, "Word of #{len} bytes exceeds max_word_size (#{@max_word_size})"
        end
        return nil if avail < header + len

        word = @buffer.byteslice(@pos + header, len)
        @pos += header + len
        compact
        word
      end

      def compact
        if @pos == @buffer.bytesize
          @buffer.clear
          @pos = 0
        elsif @pos > COMPACT_THRESHOLD
          @buffer = @buffer.byteslice(@pos, @buffer.bytesize - @pos)
          @pos = 0
        end
      end
    end
  end
end
