Rails.application.routes.draw do
  mount Blacklight::Oembed::Engine, at: 'oembed'
  mount Riiif::Engine => '/images', as: 'riiif'

  root to: 'spotlight/exhibits#index'

  get '/feed', to: 'spotlight/exhibits#index', defaults: { format: :rss }

  require 'sidekiq/web'
  authenticate :user, ->(user) { user.site_admin? } do
    mount Sidekiq::Web => '/sidekiq'
  end

  mount OkComputer::Engine, at: "/syscheck"

  devise_for :users, skip: [:sessions], controllers: { omniauth_callbacks: 'users/omniauth_callbacks' }

  devise_scope :user do
    get 'sign_in', :to => 'devise/sessions#new', :as => :new_user_session
    get 'sign_out', :to => 'devise/sessions#destroy', :as => :destroy_user_session
    get 'users/edit', :to => 'users/registrations#edit', :as => :edit_user_registration
    delete 'users/delete', :to => 'users/registrations#destroy', :as => :destroy_user_registration
  end

  mount Spotlight::Engine, at: '/' # as opposed to `at: 'spotlight'` which was generated
  mount Blacklight::Engine => '/'

  # Add items from the Digital Collections Portal (see DcpHarvester)
  resources :exhibits, only: [] do
    resources :dcp_harvesters, only: :create
  end
  # root to: "catalog#index" # replaced by spotlight root path
  concern :searchable, Blacklight::Routes::Searchable.new

  resource :catalog, only: [], as: 'catalog', path: '/catalog', controller: 'catalog' do
    concerns :searchable
  end
  concern :exportable, Blacklight::Routes::Exportable.new

  resources :solr_documents, only: [:show], path: '/catalog', controller: 'catalog' do
    concerns :exportable
  end

  resources :bookmarks do
    concerns :exportable

    collection do
      delete 'clear'
    end
  end

  get '/:exhibit_id/itempages' => 'spotlight/itempages#item_pages'

  ### TODO: Portal access is temporarily removed.  See Issue #35.
  # resources :exhibits, only: [] do
  #   resources :portal_resources, only: [:create, :update] do
  #   end
  # end
  # For details on the DSL available within this file, see http://guides.rubyonrails.org/routing.html
end
