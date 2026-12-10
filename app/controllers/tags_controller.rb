class TagsController < ApplicationController
  before_action :require_sign_in_unless_anonymous_pull!, only: [ :show, :history ]
  before_action :set_repository
  before_action :set_tag, only: [ :show, :destroy, :history ]
  before_action :authorize_delete!, only: [ :destroy ]

  def show
    @manifest = @tag.manifest
    @layers = @manifest.layers.includes(:blob).order(:position)
  end

  def destroy
    # Re-read the tag and judge protection on a freshly loaded repository
    # under the row lock a push takes, in one transaction with the audit row
    # and the delete: a policy change made before the check is honored, and
    # a failed delete leaves no audit row behind. The tag is re-read by the id
    # loaded for this request, so a same-name tag created after it was
    # deleted is not deleted in its place (the request answers 404).
    @repository.with_fresh_lock do |repository|
      tag = repository.tags.find_by!(id: @tag.id)
      repository.enforce_tag_protection!(tag.name)

      TagEvent.create!(
        repository: repository,
        tag_name: tag.name,
        action: "delete",
        previous_digest: tag.manifest.digest,
        actor: current_user.primary_identity.email,
        actor_identity_id: current_user.primary_identity_id,
        occurred_at: Time.current
      )
      tag.destroy!
    end
    redirect_to repository_path(@repository.name), notice: "Tag '#{@tag.name}' deleted."
  rescue Registry::TagProtected => e
    redirect_to repository_path(@repository.name),
      alert: "Tag '#{@tag.name}' is protected by policy '#{e.detail[:policy]}'. Change the repository's tag protection policy to delete it."
  end

  def history
    @events = TagEvent.where(repository: @repository, tag_name: @tag.name)
      .order(occurred_at: :desc)
      .page(params[:page]).per(25)
  end

  private

  def set_repository
    @repository = Repository.find_by!(name: params[:repository_name])
  end

  def set_tag
    @tag = @repository.tags.find_by!(name: params[:name])
  end

  def authorize_delete!
    authorize_for!(:delete)
  end
end
