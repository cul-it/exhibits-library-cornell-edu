# frozen_string_literal: true

require 'rails_helper'

describe DcpHarvestersController, type: :controller do
  include WebMock::API

  let(:exhibit) { create(:exhibit) }
  let(:user) { create(:user) }
  let(:feed) { Rails.root.join('spec/fixtures/dcp_feed.json').read }

  before do
    # see dcp_harvester_spec.rb: WebMock is enabled per file, and unstubbed hosts keep working
    WebMock.enable!
    WebMock.allow_net_connect!
    ENV['DCP_URL'] = 'https://dcp.example.org'
    stub_request(:get, 'https://dcp.example.org/catalog.exhibits').with(query: hash_including({})).to_return(body: feed)

    # queue the reindex instead of running it inline (it would write to Solr)
    @queue_adapter = ActiveJob::Base.queue_adapter
    ActiveJob::Base.queue_adapter = :test

    user.roles.create!(role: 'admin', resource: exhibit)
    sign_in user
  end

  after do
    ActiveJob::Base.queue_adapter = @queue_adapter
    WebMock.reset!
    WebMock.disable!
    ENV.delete('DCP_URL')
  end

  def save_items(dcp_ids)
    post :create, params: { exhibit_id: exhibit, resource: { dcp_ids:, type: 'DcpHarvester' } }
  end

  describe 'POST create' do
    it 'creates the exhibit\'s harvester and queues it for indexing' do
      expect { save_items('ss:20107986') }.to change(DcpHarvester, :count).by(1)
                                          .and have_enqueued_job(Spotlight::ReindexJob)
      expect(response).to redirect_to(Spotlight::Engine.routes.url_helpers.admin_exhibit_catalog_path(exhibit, sort: :timestamp))
    end

    it 'updates the same harvester on later saves instead of adding another resource' do
      save_items('ss:20107986')

      expect { save_items("ss:20107986\nss:9235462") }.not_to change(Spotlight::Resource, :count)
      expect(DcpHarvester.instance(exhibit).item_ids).to eq(%w[ss:20107986 ss:9235462])
    end

    it 'tells the curator which items will be skipped' do
      # the stubbed feed returns all three fixture items, so list all three
      save_items("ss:20107986\nss:9235462\nss:20632518")
      expect(flash[:alert]).to match(/\A2 of 3 DCP items were not added: ss:9235462 .*; ss:20632518 /)
    end

    it 'does not save a list with no DCP ids, and says why' do
      expect { save_items(' ') }.not_to change(Spotlight::Resource, :count)
      expect(flash[:error]).to match(/at least one DCP item id/)
    end

    it 'does not let a user without a role in the exhibit save items' do
      sign_in create(:user)
      # Spotlight answers "not found" when the user cannot read the (unpublished) exhibit
      expect { save_items('ss:20107986') }.to raise_error(ActionController::RoutingError)
      expect(DcpHarvester.where(exhibit:)).to be_empty
    end
  end
end
