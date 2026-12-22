# frozen_string_literal: true

# Adds items from the Digital Collections Portal (DCP) to an exhibit.
#
# Curators enter DCP item ids/URLs. On (re)index the items are read from DCP's
# `exhibits` feed (see DcpFeed) and a trimmed metadata document is written to the
# exhibits Solr index. Images are not copied: the documents reference DCP's IIIF
# info.json URLs, which the exhibits OpenSeadragon viewer reads directly.
#
# DCP decides which items may be read. This class decides which of those exhibits
# can technically display: images with at least one IIIF info URL.
#
# Each exhibit has one DcpHarvester (see .instance) holding its whole list of DCP
# items, like SUL's DorHarvester. Each item's latest indexing result is kept in its
# sidecar's index_status (see #record_index_status) and shown on the DCP form.
class DcpHarvester < Spotlight::Resource
  # The id in a pasted DCP item URL: ".../catalog/ss:20107986" (or "ss%3A20107986")
  CATALOG_PATH = %r{/catalog/([^/?#]+)}

  # longest side, in pixels, of the image used for feature/carousel blocks
  FULL_IMAGE_SIZE = 1200

  # most skipped items named in the curator-facing message
  MAX_SKIPS_LISTED = 5

  # most DCP items in one exhibit's list: each save fetches the whole list from DCP
  # (100 ids a request), partly while the curator waits for the skipped-items message,
  # and the list is stored in a 64 KB text column (about 5,000 ids)
  MAX_ITEMS = 1000

  self.weight = -4000

  store :data, accessors: [:dcp_ids]

  validate :dcp_ids_present
  validate :dcp_ids_within_limit

  # @return [DcpHarvester] the exhibit's harvester, new if it has none yet
  def self.instance(exhibit)
    find_or_initialize_by(exhibit:)
  end

  def self.indexing_pipeline
    @indexing_pipeline ||= super.dup.tap do |pipeline|
      # the source gets the job tracker (when reindexing in a job) so skipped items are reported on the job page
      pipeline.sources = [
        ->(context) { context.resource.dcp_documents(job_tracker: context.additional_parameters[:job_tracker]) }
      ]

      pipeline.transforms = [
        ->(data, p) { data.merge(p.context.resource.solr_document(p.source)) }
      ] + pipeline.transforms

      pipeline.post_processes += [
        ->(_data, p) { p.context.resource.record_index_status(p.source['id'], ok: true) }
      ]
    end
  end

  # @return [Array<String>] DCP ids from the free-text field: ids or item URLs, separated by
  #   spaces, new lines or commas. Ids are kept as DCP has them; whether DCP has the item,
  #   and whether exhibits can display it, is reported when indexing (see #skipped_items).
  def item_ids
    dcp_ids.to_s.split(/[\s,]+/).filter_map { |entry| parse_item_id(entry) }.uniq
  end

  # Source for the indexing pipeline: feed documents exhibits can display.
  #
  # Items that are not returned are recorded as skipped, with the reason, on the
  # job tracker (when given) so curators can see why an item was not added.
  # The pipeline asks for its source more than once per run (item count, then the
  # items), so DCP is fetched once and each skip is reported once per job tracker.
  #
  # @param job_tracker [Spotlight::JobTracker, nil]
  def dcp_documents(job_tracker: nil)
    fetch_dcp_documents
    record_skipped_statuses
    report_to(job_tracker)
    @displayable_documents
  end

  # Records an item's latest indexing result on its sidecar in this exhibit, creating
  # the sidecar if needed (so items that were never added still have a status).
  # Keys are strings and the time an ISO 8601 string, so the YAML column loads safely.
  #
  # @param dcp_id [String] e.g. "ss:20107986"
  # @param ok [Boolean] whether the item was indexed
  # @param message [String, nil] why it was not
  def record_index_status(dcp_id, ok:, message: nil)
    sidecar = exhibit.solr_document_sidecars.create_or_find_by!(document_id: document_id_for(dcp_id),
                                                                document_type: document_model.to_s)
    sidecar.update!(resource: self,
                    index_status: { 'ok' => ok, 'message' => message, 'timestamp' => Time.current.iso8601 }.compact)
  end

  # Latest indexing result for each listed DCP item, in list order.
  #
  # @return [Array<Hash>] :id, :state (:ok, :skipped or :pending), :message, :timestamp (Time or nil)
  def item_statuses
    sidecars = exhibit.solr_document_sidecars
                      .where(document_type: document_model.to_s, document_id: item_ids.map { document_id_for(it) })
                      .index_by(&:document_id)

    item_ids.map do |dcp_id|
      status = sidecars[document_id_for(dcp_id)]&.index_status.presence || {}
      state = if status.empty?
                :pending
              else
                status['ok'] ? :ok : :skipped
              end
      { id: dcp_id, state:, message: status['message'], timestamp: (Time.zone.parse(status['timestamp']) if status['timestamp']) }
    end
  end

  # @return [Array<Hash>] items that cannot be added, each with :id and :reason
  #   (fetches from DCP if that has not happened yet)
  def skipped_items
    fetch_dcp_documents
    @skipped
  end

  # Short message for curators about items that were not added, or nil if none were skipped.
  # Kept brief because it is shown as a flash message (stored in the session cookie).
  def skipped_summary
    items = skipped_items
    return if items.empty?

    listed = items.first(MAX_SKIPS_LISTED).map { |item| "#{item[:id]} (#{item[:reason]})" }
    more = items.size - listed.size

    "#{items.size} of #{item_ids.size} DCP items were not added: #{listed.join('; ')}" \
      "#{" and #{more} more (see the job details)" if more.positive?}"
  end

  # @param doc [Hash] one document from the DCP feed
  # @return [Hash] exhibits Solr fields
  def solr_document(doc)
    {
      id: document_id(doc),
      full_title_tesim: doc['title'],
      Spotlight::Engine.config.thumbnail_field => doc['thumbnail_url'],
      Spotlight::Engine.config.full_image_field => full_image_url(doc),
      exhibit.blacklight_config.show.tile_source_field => doc['iiif_info_urls'],
      dcp_id_ssi: doc['id'],
      dcp_url_ssi: doc['dcp_url'],
      dcp_creator_tesim: doc['creator'],
      dcp_collection_ssim: doc['collection'],
      dcp_work_type_ssim: doc['work_type'],
      dcp_identifier_tesim: doc['identifier'],
      dcp_date_ssim: date_range(doc)
    }.compact_blank
  end

  private

  def document_id(doc)
    document_id_for(doc['id'])
  end

  # The whole DCP id is kept, so ids from different DCP sources (ss:1234, 1234) cannot collide
  # and the DCP item can be found from the exhibits id. The prefix keeps them apart from
  # upload ids ("<exhibit id>-<upload id>").
  def document_id_for(dcp_id)
    "dcp-#{dcp_id}"
  end

  # The DCP id in an id or item URL (JSTOR ids look like "ss:20107986", DLXS ids like
  # "chla2863954_2676"), or nil for a URL that is not a DCP item page. Other entries are
  # kept as typed: DCP decides whether they are ids, and any it does not return are
  # reported as not available, so curators can see and fix a mistyped entry.
  #
  # @return [String, nil]
  def parse_item_id(entry)
    id = CGI.unescape(entry[CATALOG_PATH, 1] || entry)
    return if id.blank? || id.include?('://') # blank: split leaves one before leading spaces or commas

    id.sub(/\Ass:/i, 'ss:') # DCP's JSTOR prefix is lowercase
  end

  # Once per instance: the pipeline asks for its source more than once per run
  def record_skipped_statuses
    return if @statuses_recorded

    @skipped.each { |skip| record_index_status(skip[:id], ok: false, message: skip[:reason]) }
    @statuses_recorded = true
  end

  # Image used by feature/carousel blocks and the cropper: the first image, size-bounded
  # (originals are ~4000px wide), built with the IIIF Image API like DCP's thumbnails.
  def full_image_url(doc)
    info_url = Array(doc['iiif_info_urls']).first
    return if info_url.blank?

    "#{info_url.delete_suffix('/info.json')}/full/!#{FULL_IMAGE_SIZE},#{FULL_IMAGE_SIZE}/0/default.jpg"
  end

  def fetch_dcp_documents
    return if @displayable_documents

    documents = DcpFeed.new.documents(item_ids)
    @skipped = (item_ids - documents.pluck('id')).map do |id|
      { id:, reason: 'not available from DCP (it may not be published or may be restricted)' }
    end

    @displayable_documents = documents.select do |doc|
      reason = skip_reason(doc)
      @skipped << { id: doc['id'], reason: } if reason
      reason.nil?
    end

    @skipped.each { |skip| Rails.logger.warn("DcpHarvester #{id}: skipping #{skip[:id]}: #{skip[:reason]}") }
  end

  # @return [String, nil] why exhibits cannot display this document, or nil if it can
  #
  # DCP's `format` field describes the item, not its media (PDFs are format "Image"),
  # so decide from the media file extensions against what exhibits already accepts for images.
  def skip_reason(doc)
    extensions = file_extensions(doc)
    return if doc['iiif_info_urls'].present? && extensions.any? && (extensions - allowed_extensions).empty?

    "not a displayable IIIF image (file extensions: #{extensions.join(', ').presence || 'unknown'}; " \
      "allowed: #{allowed_extensions.join(', ')})"
  end

  # Writes one warning per skipped item, and a summary, to the job tracker (once per tracker)
  def report_to(job_tracker)
    return if job_tracker.nil? || @reported_to == job_tracker.id

    @skipped.each do |skip|
      job_tracker.append_log_entry(type: :warning, exhibit:, resource_id: id, dcp_id: skip[:id],
                                   message: "Skipped #{skip[:id]}: #{skip[:reason]}")
    end
    job_tracker.append_log_entry(type: :info, exhibit:, resource_id: id,
                                 message: "DCP items: #{@displayable_documents.size} of #{item_ids.size} can be added" \
                                          "#{" (#{@skipped.size} skipped)" if @skipped.any?}")
    @reported_to = job_tracker.id
  end

  def file_extensions(doc)
    Array(doc['file_extensions']).map { |ext| ext.to_s.downcase.delete_prefix('.') }
  end

  def allowed_extensions
    Spotlight::Engine.config.allowed_upload_extensions.map { |ext| ext.to_s.downcase.delete_prefix('.') }
  end

  def date_range(doc)
    first, last = doc.values_at('earliest_date', 'latest_date')
    return if first.blank?

    [first == last || last.blank? ? first.to_s : "#{first}–#{last}"]
  end

  def dcp_ids_present
    errors.add(:dcp_ids, 'must include at least one DCP item id (like ss:20107986) or item URL') if item_ids.empty?
  end

  def dcp_ids_within_limit
    count = item_ids.size
    return if count <= MAX_ITEMS

    errors.add(:dcp_ids, "can list at most #{MAX_ITEMS.to_fs(:delimited)} DCP items " \
                         "(this list has #{count.to_fs(:delimited)})")
  end
end
