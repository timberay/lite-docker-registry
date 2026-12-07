# Injection seams for the tag delete paths (delete-auth.DA3): registry
# manifest DELETE, web tag DELETE and the retention job. Each restores the
# real method in `ensure` so a failing assertion cannot leak a stub.
module TagDeleteHelpers
  private

  # Runs the block (the delete request) with +hook+ called once when the
  # request authorizes the delete: after it has loaded the repository and
  # before any protection check. A change made by +hook+ is committed before
  # the in-transaction check, so the delete must see it.
  def on_delete_authorization(hook)
    fired = false
    original = Repository.instance_method(:deletable_by?)
    Repository.define_method(:deletable_by?) do |identity|
      unless fired
        fired = true
        hook.call
      end
      original.bind_call(self, identity)
    end
    result = yield
    assert fired, "the delete was never authorized: the seam was not reached"
    result
  ensure
    Repository.define_method(:deletable_by?, original) if original
  end

  # Makes the first Tag#destroy! run +hook+ instead of deleting when +hook+
  # raises, or run +hook+ after deleting otherwise; later calls are real.
  def on_first_tag_destroy(after: nil, raise_error: nil)
    fired = false
    original = Tag.instance_method(:destroy!)
    Tag.define_method(:destroy!) do
      next original.bind_call(self) if fired

      fired = true
      raise raise_error if raise_error

      original.bind_call(self).tap { after&.call }
    end
    yield
    assert fired, "no tag was destroyed: the seam was not reached"
  ensure
    Tag.define_method(:destroy!, original) if original
  end
end
