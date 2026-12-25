# frozen_string_literal: true

## Converts the words sent to the device
module MTik::Text
  ## "=name=value", "?name=value", "?>name=value" and ".tag=value"
  FIELD = /\A(?:\?[<>=]?|=|\.)([\w.\-]+)=/n.freeze

  def self.to_iso_8859_1(word)
    text = word.dup.force_encoding(Encoding::UTF_8)
    raise invalid_byte_error(text) unless text.valid_encoding?

    ## The device has no combining marks: a decomposed accent (usual in text
    ## typed on a Mac) has to become the single character first
    text.unicode_normalize(:nfc).encode(Encoding::ISO_8859_1)
  rescue Encoding::UndefinedConversionError => e
    character = e.error_char
    raise MTik::UnsupportedTextError.new(
      format('character U+%04X does not exist in ISO-8859-1', character.ord),
      field: field_of(text), character: character
    ), cause: nil
  end

  def self.invalid_byte_error(text)
    byte = text.each_char.find { |char| !char.valid_encoding? }.getbyte(0)
    MTik::UnsupportedTextError.new(format('byte 0x%02X is not valid UTF-8', byte), field: field_of(text))
  end

  ## Matched on bytes, since the text may be invalid UTF-8
  def self.field_of(text)
    name = text.b[FIELD, 1]
    name&.force_encoding(Encoding::UTF_8)
  end

  private_class_method :invalid_byte_error, :field_of
end
