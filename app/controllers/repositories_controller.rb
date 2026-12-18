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
    # Bulk reference decrements and deletion must be atomic to keep counts
    # accurate for blobs shared with other repositories if deletion fails.
    ActiveRecord::Base.transaction do
      decrement_blob_references
      delete_repository_children
      @repository.destroy!
    end

    redirect_to root_path, notice: "Repository '#{@repository.name}' deleted."
  end

  private

  def decrement_blob_references
    sql = <<~SQL
      UPDATE blobs
      SET references_count = COALESCE(blobs.references_count, 0) - layer_counts.count
      FROM (
        SELECT layers.blob_id, COUNT(*) AS count
        FROM layers
        JOIN manifests ON layers.manifest_id = manifests.id
        WHERE manifests.repository_id = ?
        GROUP BY layers.blob_id
      ) AS layer_counts
      WHERE blobs.id = layer_counts.blob_id
    SQL
    bind = ActiveRecord::Relation::QueryAttribute.new("repository_id", @repository.id, Manifest.type_for_attribute("repository_id"))
    Blob.with_connection { |connection| connection.exec_update(sql, "Decrement blob references", [ bind ]) }
  end

  def delete_repository_children
    manifests = Manifest.where(repository_id: @repository.id)
    Tag.where(repository_id: @repository.id).delete_all
    PullEvent.where(manifest_id: manifests.select(:id)).delete_all
    Layer.where(manifest_id: manifests.select(:id)).delete_all
    manifests.delete_all
    TagEvent.where(repository_id: @repository.id).delete_all
    BlobUpload.where(repository_id: @repository.id).delete_all
    RepositoryMember.where(repository_id: @repository.id).delete_all
  end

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
