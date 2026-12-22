# frozen_string_literal: true

require 'net/http'

# Reads items from the Digital Collections Portal (DCP) `exhibits` JSON feed
# (`/catalog.exhibits`, see ExhibitsFeedDocument in digital-library-cornell-edu).
#
# DCP decides which items exhibits may read: whatever its catalog filters allow.
# Items DCP does not return (unknown, unpublished, restricted) are simply absent.
# What exhibits can technically display is decided here, in DcpHarvester.
#
# The DCP base URL comes from ENV['DCP_URL'] (e.g. the dev or production DCP).
class DcpFeed
  class Error < StandardError; end

  # ids per request: DCP's SearchBuilder::MAX_IDS. Must not be above it: DCP ignores the rest,
  # and exhibits would report those items as not available from DCP.
  BATCH_SIZE = 100
  # Blacklight only applies a query (even an empty one) when a search_field is given;
  # without it the catalog returns no documents.
  SEARCH_FIELD = 'all_fields'

  # @return [String, nil] the DCP base URL without a trailing slash, or nil if DCP_URL is not set
  def self.base_url
    ENV.fetch('DCP_URL', nil).presence&.chomp('/')
  end

  def initialize(base_url: self.class.base_url)
    raise Error, 'DCP_URL is not set' if base_url.blank?

    @base_url = base_url.chomp('/')
  end

  # @param ids [Array<String>] DCP ids, e.g. "ss:20107986"
  # @return [Array<Hash>] feed documents DCP returned for those ids
  def documents(ids)
    ids.uniq.each_slice(BATCH_SIZE).flat_map { |batch| search(batch) }
  end

  private

  # Looks ids up with DCP's `ids` parameter (an exact id filter), not a `q` query:
  # DCP's search handler can treat several ids in `q` as AND, returning nothing.
  def search(ids)
    uri = URI("#{@base_url}/catalog.exhibits")
    # the only request shape DCP's feed accepts (see ExhibitsFeedRestriction in digital-library-cornell-edu);
    # DCP returns all the requested items in one page
    uri.query = URI.encode_www_form(search_field: SEARCH_FIELD, q: '', ids: ids.join(','))

    JSON.parse(get(uri)).dig('response', 'docs') || []
  rescue JSON::ParserError => e
    raise Error, "DCP returned invalid JSON: #{e.message}"
  end

  def get(uri)
    response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https',
                                                   open_timeout: 5, read_timeout: 30) do |http|
      http.get(uri.request_uri)
    end
    raise Error, "DCP responded #{response.code} for #{uri}" unless response.is_a?(Net::HTTPSuccess)

    response.body
  rescue SocketError, SystemCallError, Net::OpenTimeout, Net::ReadTimeout => e
    raise Error, "Could not reach DCP at #{uri.host}: #{e.message}"
  end
end
