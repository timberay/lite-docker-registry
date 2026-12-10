class RepositoriesController < ApplicationController
  before_action :require_sign_in_unless_anonymous_pull!, only: [ :index, :show ]
  before_action :authorize_update!,  only: [ :update ]
  before_action :set_repository_for_authz, only: [ :destroy ]

  def index
    @repositories = Repository.all.order(updated_at: :desc)

    if params[:q].present?
      q = "%#{params[:q]}%"
      @repositories = @repositories.where("name LIKE ? OR description LIKE ? OR maintainer LIKE ?", q, q, q)
    end

    case params[:sort]
    when "name" then @repositories = @repositories.reorder(:name)
    when "size" then @repositories = @repositories.reorder(total_size: :desc)
    when "pulls"
      @repositories = @repositories
        .left_joins(:manifests)
        .group(:id)
        .reorder(Arel.sql("COALESCE(SUM(manifests.pull_count), 0) DESC"))
    end
  end

  def show
    @repository = Repository.find_by!(name: params[:name])
    @tags = @repository.tags.includes(:manifest).order(updated_at: :desc)
  end

  def update
    if @repository.update(repository_params)
      redirect_to repository_path(@repository.name), notice: "Repository updated."
    else
      @tags = @repository.tags.includes(:manifest).order(updated_at: :desc)
      flash.now[:alert] = @repository.errors.full_messages.to_sentence
      render :show, status: :unprocessable_content
    end
  end

  def destroy
    # Decrementing shared-blob ref counts and destroying the repository must be
    # atomic: a failure after the decrement loop would mass-undercount blobs
    # shared with OTHER repositories and expose them to premature GC.
    ActiveRecord::Base.transaction do
      @repository.manifests.includes(layers: :blob).find_each do |manifest|
        manifest.layers.each { |layer| layer.blob.decrement!(:references_count) }
      end

      @repository.destroy!
    end

    redirect_to root_path, notice: "Repository '#{@repository.name}' deleted."
  end

  private

  def authorize_update!
    @repository = Repository.find_by!(name: params[:name])
    authorize_for!(:write)
  end

  def set_repository_for_authz
    @repository = Repository.find_by!(name: params[:name])
    authorize_for!(:delete)
  end

  def repository_params
    params.expect(repository: [ :description, :maintainer, :tag_protection_policy, :tag_protection_pattern ])
  end
end
