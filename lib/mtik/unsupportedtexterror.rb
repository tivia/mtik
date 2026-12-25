# frozen_string_literal: true

## Raised for text that cannot go to the device, which stores ISO-8859-1. The
## value never enters the message, nor a cause: it may be a password.
class MTik::UnsupportedTextError < MTik::Error
  ## +field+ is nil when the word does not name one; +character+ is nil when the
  ## text is not valid UTF-8
  attr_reader :field, :character

  def initialize(message, field: nil, character: nil)
    @field = field
    @character = character
    super(field ? "field '#{field}': #{message}" : message)
  end
end
