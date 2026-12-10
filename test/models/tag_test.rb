require "test_helper"

class TagTest < ActiveSupport::TestCase
  def repository
    @repository ||= Repository.create!(name: "test-repo", owner_identity: identities(:tonny_google))
  end

  def manifest
    @manifest ||= Manifest.create!(
      repository: repository,
      digest: "sha256:abc",
      media_type: "application/vnd.docker.distribution.manifest.v2+json",
      payload: "{}",
      size: 100
    )
  end

  test "validations requires name" do
    tag = Tag.new(repository: repository, manifest: manifest, name: nil)
    refute tag.valid?
  end

  test "validations requires unique name per repository" do
    Tag.create!(repository: repository, manifest: manifest, name: "latest")
    t2 = Tag.new(repository: repository, manifest: manifest, name: "latest")
    refute t2.valid?
  end

  # --- INT-05: a manifest records when it lost its last tag ---

  test "a manifest starts untagged and creating a tag clears its untagged time" do
    assert_not_nil manifest.untagged_at, "a manifest is untagged from the moment it is stored"

    Tag.create!(repository: repository, manifest: manifest, name: "v1")

    assert_nil manifest.reload.untagged_at
  end

  test "moving the last tag away marks the old manifest untagged and the new one tagged" do
    other = Manifest.create!(repository: repository, digest: "sha256:def", media_type: manifest.media_type,
                             payload: "{}", size: 1)
    tag = Tag.create!(repository: repository, manifest: manifest, name: "stable")

    freeze_time do
      tag.update!(manifest: other)

      assert_equal Time.current, manifest.reload.untagged_at
      assert_nil other.reload.untagged_at
    end
  end

  test "moving one of two tags away leaves the old manifest tagged" do
    other = Manifest.create!(repository: repository, digest: "sha256:def", media_type: manifest.media_type,
                             payload: "{}", size: 1)
    Tag.create!(repository: repository, manifest: manifest, name: "v1")
    moved = Tag.create!(repository: repository, manifest: manifest, name: "stable")

    moved.update!(manifest: other)

    assert_nil manifest.reload.untagged_at
  end

  test "deleting the last tag marks the manifest untagged, deleting one of two does not" do
    first = Tag.create!(repository: repository, manifest: manifest, name: "v1")
    last = Tag.create!(repository: repository, manifest: manifest, name: "v2")

    first.destroy!
    assert_nil manifest.reload.untagged_at

    freeze_time do
      last.destroy!
      assert_equal Time.current, manifest.reload.untagged_at
    end
  end

  # --- INT-01: a tag records its own push time ---

  test "a new tag records its push time" do
    freeze_time do
      tag = Tag.create!(repository: repository, manifest: manifest, name: "v1")

      assert_equal Time.current, tag.reload.pushed_at
    end
  end

  test "the schema fills pushed_at for an insert that omits it (code from before the column)" do
    now = ActiveRecord::Base.connection.quote(Time.current)
    ActiveRecord::Base.connection.execute(
      "INSERT INTO tags (repository_id, manifest_id, name, created_at, updated_at) " \
      "VALUES (#{repository.id}, #{manifest.id}, 'legacy', #{now}, #{now})"
    )

    assert_in_delta Time.current, Tag.find_by!(name: "legacy").pushed_at, 5.seconds
  end
end
