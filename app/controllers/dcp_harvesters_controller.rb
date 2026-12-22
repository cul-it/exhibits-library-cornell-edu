# frozen_string_literal: true

# Saves the exhibit's DcpHarvester from the "DCP" item form.
#
# Each exhibit has one DcpHarvester (like SUL's DorHarvester): the form edits its
# whole list of DCP items, so submitting again updates that list instead of adding
# another resource.
class DcpHarvestersController < Spotlight::ResourcesController
  # runs after Spotlight's load_and_authorize_resource, which builds a new resource
  before_action :use_exhibit_harvester, only: :create

  # Indexing runs in a background job, so to tell the curator right away which items
  # will be skipped, DCP is also checked here (one extra request).
  def create
    super
    flash_skipped_items if response.redirect?
  end

  private

  def resource_class
    DcpHarvester
  end

  def use_exhibit_harvester
    @resource = DcpHarvester.instance(@exhibit)
    authorize!(@resource.persisted? ? :update : :create, @resource)
    @resource.dcp_ids = resource_params[:dcp_ids]
  end

  def flash_skipped_items
    summary = @resource.skipped_summary
    flash[:alert] = summary if summary
  rescue DcpFeed::Error => e
    flash[:alert] = "Your items were queued, but DCP could not be checked right now (#{e.message})."
  end
end
