# Injection seams for Repository.find_or_create_by_name! first-write race
# tests (write-path.R2b). Restore the real class methods in `ensure` so a
# failing assertion cannot leak a stub into later tests in the same process.
module RepositoryRaceHelpers
  private

  # Simulates the race window: the first lookup misses (the winner has not
  # committed yet), every later lookup sees the real table.
  def miss_first_find_by
    original = Repository.method(:find_by)
    missed = false
    Repository.define_singleton_method(:find_by) do |*args, **kwargs|
      next original.call(*args, **kwargs) if missed

      missed = true
      nil
    end
    result = yield
    assert missed, "Repository.find_by was never called: the race seam was not reached"
    result
  ensure
    Repository.singleton_class.send(:remove_method, :find_by)
  end

  def raise_on_create(error)
    called = false
    # Like the real create!, hand the block the instance being created before
    # failing, so the code under test can tell its own record from others.
    Repository.define_singleton_method(:create!) do |*, **, &block|
      called = true
      block&.call(Repository.new)
      raise error
    end
    result = yield
    assert called, "Repository.create! was never called: the race seam was not reached"
    result
  ensure
    Repository.singleton_class.send(:remove_method, :create!)
  end
end
