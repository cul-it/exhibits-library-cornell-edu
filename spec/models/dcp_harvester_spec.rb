# frozen_string_literal: true

require 'rails_helper'

# The DCP feed fixture (spec/fixtures/dcp_feed.json) is shaped like a real
# /catalog.exhibits response: ss:20107986 is a two-image compound jpg;
# ss:9235462 is audio and ss:20632518 is a PDF (DCP format "Image", but with IIIF
# urls), neither of which exhibits can display.
describe DcpHarvester do
  subject(:resource) { described_class.new(exhibit:, dcp_ids:) }

  let(:exhibit) { create(:exhibit) }
  let(:dcp_ids) do
    "ss:20107986\nhttps://digital.library.cornell.edu/catalog/ss%3A9235462\nss:20632518\nss:20107986"
  end
  let(:feed) { JSON.parse(Rails.root.join('spec/fixtures/dcp_feed.json').read) }

  # WebMock's RSpec integration is not loaded suite-wide (that would also block Solr connections
  # in other specs), so enable it for this file only; unstubbed hosts keep working.
  include WebMock::API

  before do
    WebMock.enable!
    WebMock.allow_net_connect!
    ENV['DCP_URL'] = 'https://dcp.example.org'
  end

  after do
    WebMock.reset!
    WebMock.disable!
    ENV.delete('DCP_URL')
  end

  describe '.instance' do
    it 'returns the exhibit\'s existing harvester, so each exhibit has one' do
      resource.save!
      expect(described_class.instance(exhibit)).to eq(resource)
    end

    it 'builds a new harvester when the exhibit has none' do
      expect(described_class.instance(exhibit)).to be_new_record.and(have_attributes(exhibit:))
    end
  end

  describe '#item_ids' do
    it 'extracts unique ids from ids and pasted URLs' do
      expect(resource.item_ids).to eq(%w[ss:20107986 ss:9235462 ss:20632518])
    end

    it 'keeps DCP ids without the JSTOR ss: prefix, like DLXS ids' do
      resource.dcp_ids = "chla2863954_2676\nhttps://digital.library.cornell.edu/catalog/chla2863954_2677?q=x"
      expect(resource.item_ids).to eq(%w[chla2863954_2676 chla2863954_2677])
    end

    it 'accepts commas between ids and normalizes the ss: prefix' do
      resource.dcp_ids = " ,SS:1, ss:2,ss:3\n"
      expect(resource.item_ids).to eq(%w[ss:1 ss:2 ss:3])
    end

    it 'keeps mistyped entries, so they are reported as not available instead of disappearing' do
      resource.dcp_ids = '(ss:1) ss:2;'
      expect(resource.item_ids).to eq(%w[(ss:1) ss:2;])
    end

    it 'ignores URLs that are not DCP item pages' do
      resource.dcp_ids = 'https://digital.library.cornell.edu/ ss:1'
      expect(resource.item_ids).to eq(%w[ss:1])
    end
  end

  describe 'validation' do
    it 'requires at least one DCP id' do
      resource.dcp_ids = ' https://digital.library.cornell.edu/ '
      expect(resource).not_to be_valid
      expect(resource.errors[:dcp_ids]).to be_present
    end

    it "allows up to #{described_class::MAX_ITEMS} distinct DCP ids" do
      resource.dcp_ids = (1..described_class::MAX_ITEMS).map { |n| "ss:#{n}" }.join("\n") + "\nss:1"
      expect(resource).to be_valid
    end

    it 'refuses a longer list, saying how long it is' do
      resource.dcp_ids = (1..(described_class::MAX_ITEMS + 1)).map { |n| "ss:#{n}" }.join("\n")
      expect(resource).not_to be_valid
      expect(resource.errors[:dcp_ids]).to include('can list at most 1,000 DCP items (this list has 1,001)')
    end
  end

  describe 'DcpFeed batching' do
    it 'asks DCP for at most 100 ids a request' do
      stub_request(:get, 'https://dcp.example.org/catalog.exhibits').with(query: hash_including({}))
                                                                      .to_return(body: { response: { docs: [] } }.to_json)
      DcpFeed.new.documents((1..250).map { |n| "ss:#{n}" })

      assert_requested(:get, 'https://dcp.example.org/catalog.exhibits', query: hash_including({}), times: 3)
    end
  end

  describe '#dcp_documents' do
    before do
      stub_request(:get, 'https://dcp.example.org/catalog.exhibits')
        .with(query: hash_including('search_field' => 'all_fields', 'ids' => 'ss:20107986,ss:9235462,ss:20632518'))
        .to_return(body: feed.to_json)
    end

    it 'keeps only documents whose media files exhibits can display (not audio or PDF)' do
      expect(resource.dcp_documents.pluck('id')).to eq(['ss:20107986'])
    end

    it 'compares file extensions case-insensitively against the allowed image extensions' do
      feed['response']['docs'].first['file_extensions'] = ['JPG']
      stub_request(:get, 'https://dcp.example.org/catalog.exhibits').with(query: hash_including({}))
                                                                      .to_return(body: feed.to_json)
      expect(resource.dcp_documents.pluck('id')).to include('ss:20107986')
    end

    describe '#skipped_summary' do
      it 'names each skipped item and why, for the flash message shown after adding items' do
        expect(resource.skipped_summary).to match(/\A2 of 3 DCP items were not added: ss:9235462 \(.*mp3.*\); ss:20632518 \(.*pdf.*\)\z/)
      end

      it 'is nil when nothing was skipped' do
        resource.dcp_ids = 'ss:20107986'
        stub_request(:get, 'https://dcp.example.org/catalog.exhibits').with(query: hash_including('ids' => 'ss:20107986'))
                                                                        .to_return(body: { response: { docs: feed['response']['docs'].first(1) } }.to_json)
        expect(resource.skipped_summary).to be_nil
      end

      it 'lists only a few items and points to the job details for the rest' do
        resource.dcp_ids = (1..8).map { |n| "ss:#{n}" }.join(' ')
        stub_request(:get, 'https://dcp.example.org/catalog.exhibits').with(query: hash_including({}))
                                                                        .to_return(body: { response: { docs: [] } }.to_json)

        summary = resource.skipped_summary
        expect(summary).to start_with('8 of 8 DCP items were not added: ss:1 (not available from DCP')
        expect(summary).to include('ss:5 (').and end_with('and 3 more (see the job details)')
        expect(summary).not_to include('ss:6')
      end
    end

    context 'with a job tracker' do
      let(:job_tracker) { instance_double(Spotlight::JobTracker, id: 1, append_log_entry: nil) }

      it 'reports each skipped item and why, so curators can see it on the job page' do
        resource.dcp_documents(job_tracker:)

        expect(job_tracker).to have_received(:append_log_entry)
          .with(hash_including(type: :warning, message: /Skipped ss:9235462: .*mp3/)).once
        expect(job_tracker).to have_received(:append_log_entry)
          .with(hash_including(type: :warning, message: /Skipped ss:20632518: .*pdf/)).once
        expect(job_tracker).to have_received(:append_log_entry)
          .with(hash_including(type: :info, message: /1 of 3 can be added \(2 skipped\)/)).once
      end

      it 'fetches DCP once and reports once even when the pipeline asks for the source repeatedly' do
        3.times { resource.dcp_documents(job_tracker:) }

        assert_requested(:get, 'https://dcp.example.org/catalog.exhibits', query: hash_including({}), times: 1)
        expect(job_tracker).to have_received(:append_log_entry).exactly(3).times # 2 warnings + 1 summary
      end

      it 'reports ids DCP does not return' do
        feed['response']['docs'].reject! { |doc| doc['id'] == 'ss:20632518' }
        stub_request(:get, 'https://dcp.example.org/catalog.exhibits').with(query: hash_including({}))
                                                                        .to_return(body: feed.to_json)
        resource.dcp_documents(job_tracker:)

        expect(job_tracker).to have_received(:append_log_entry)
          .with(hash_including(type: :warning, message: /Skipped ss:20632518: not available from DCP/))
      end
    end

    describe 'item statuses' do
      before { resource.save! }

      it 'records each skipped item and why on its sidecar' do
        resource.dcp_documents

        status = exhibit.solr_document_sidecars.find_by!(document_id: 'dcp-ss:9235462').index_status
        expect(status).to include('ok' => false, 'message' => /mp3/, 'timestamp' => be_present)
      end

      it 'links the sidecar to this harvester' do
        resource.dcp_documents
        expect(exhibit.solr_document_sidecars.find_by!(document_id: 'dcp-ss:20632518').resource).to eq(resource)
      end

      it 'lists every item in order: added, skipped, or waiting to be indexed' do
        resource.dcp_documents
        resource.record_index_status('ss:20107986', ok: true)
        resource.dcp_ids += "\nss:1"

        expect(resource.item_statuses).to match([
          include(id: 'ss:20107986', state: :ok, message: nil, timestamp: be_a(ActiveSupport::TimeWithZone)),
          include(id: 'ss:9235462', state: :skipped, message: /mp3/),
          include(id: 'ss:20632518', state: :skipped, message: /pdf/),
          include(id: 'ss:1', state: :pending, timestamp: nil)
        ])
      end

      it 'replaces an item\'s earlier status, e.g. when DCP stops returning it' do
        resource.record_index_status('ss:20107986', ok: true)
        resource.record_index_status('ss:20107986', ok: false, message: 'not available from DCP')

        expect(exhibit.solr_document_sidecars.where(document_id: 'dcp-ss:20107986').count).to eq(1)
        expect(resource.item_statuses.first).to include(state: :skipped, message: 'not available from DCP')
      end
    end

    it 'skips gif, which DCP does not show in its image viewer either' do
      feed['response']['docs'].first['file_extensions'] = ['gif']
      stub_request(:get, 'https://dcp.example.org/catalog.exhibits').with(query: hash_including({}))
                                                                      .to_return(body: feed.to_json)
      expect(resource.dcp_documents).to be_empty
    end
  end

  describe '#solr_document' do
    subject(:solr_doc) { resource.solr_document(feed['response']['docs'].first) }

    it 'maps the feed document to exhibits Solr fields' do
      expect(solr_doc).to include(
        id: 'dcp-ss:20107986',
        full_title_tesim: 'Porpita porpita',
        dcp_id_ssi: 'ss:20107986',
        dcp_url_ssi: 'https://digital.library.cornell.edu/catalog/ss:20107986',
        dcp_creator_tesim: 'Smith, Claire',
        dcp_collection_ssim: 'Cornell Collection of Blaschka Invertebrate Models'
      )
    end

    it 'references every IIIF image, in order, without copying them' do
      tile_sources = solr_doc[exhibit.blacklight_config.show.tile_source_field]
      expect(tile_sources.length).to eq(2)
      expect(tile_sources).to all(start_with('https://stewardship.jstor.org/ipms/').and(end_with('/info.json')))
    end

    it 'sets the thumbnail' do
      expect(solr_doc[Spotlight::Engine.config.thumbnail_field]).to end_with('/full/!400,400/0/default.jpg')
    end

    it 'sets a size-bounded full image from the first IIIF image' do
      first_info = feed['response']['docs'].first['iiif_info_urls'].first
      expect(solr_doc[Spotlight::Engine.config.full_image_field])
        .to eq("#{first_info.delete_suffix('/info.json')}/full/!1200,1200/0/default.jpg")
    end
  end

  describe 'DcpFeed' do
    it 'raises a clear error when DCP_URL is not set' do
      ENV.delete('DCP_URL')
      expect { DcpFeed.new }.to raise_error(DcpFeed::Error, /DCP_URL/)
    end

    it 'raises when DCP responds with an error' do
      stub_request(:get, %r{dcp.example.org/catalog.exhibits}).to_return(status: 500)
      expect { DcpFeed.new.documents(['ss:1']) }.to raise_error(DcpFeed::Error, /500/)
    end
  end
end
