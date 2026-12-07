class Manifest < ApplicationRecord
  belongs_to :repository
  has_many :tags, dependent: :nullify
  has_many :layers, dependent: :destroy
  has_many :blobs, through: :layers
  # One set-based DELETE inside the caller's delete transaction; PullEvent
  # has no callbacks to run.
  has_many :pull_events, dependent: :delete_all

  validates :digest, presence: true, uniqueness: { scope: :repository_id }
  validates :media_type, presence: true
  validates :payload, presence: true
  validates :size, presence: true
end
