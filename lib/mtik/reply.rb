# frozen_string_literal: true

module MTik
  ## A reply is the list of sentences (Hashes) received for one request.
  ## It is a plain Array with a few helpers.
  class Reply < Array
    ## First sentence that contains +key+ (e.g. '!trap', '!done').
    def find_sentence(key) = find { |sentence| sentence.key?(key) }

    ## Every sentence that contains +key+.
    def find_sentences(key) = select { |sentence| sentence.key?(key) }

    def trap = find_sentence('!trap')
    def trap? = !trap.nil?
    def done? = !find_sentence('!done').nil?

    ## Only the data sentences ('!re'), without the control keys.
    def records
      find_sentences('!re').map { |s| s.reject { |k, _| k == '!re' || k == '.tag' } }
    end

    ## Value returned by '!done' (=ret=), e.g. the .id of an "add" command or
    ## the number of a "count-only" query.
    def ret = find_sentence('ret')&.fetch('ret')
  end
end
