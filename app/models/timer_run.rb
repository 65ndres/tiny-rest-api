# frozen_string_literal: true

class TimerRun < ApplicationRecord
  belongs_to :user, optional: true
  belongs_to :baby, optional: true

  enum :run_type, {
    sleeping: "sleeping",
    nursing_left: "nursing_left",
    nursing_right: "nursing_right",
    bottle: "bottle",
    diaper: "diaper"
  }, validate: true

  # Saved as a single moment (start == end, duration 0), never as a running timer.
  INSTANT_RUN_TYPES = %w[bottle diaper].freeze

  scope :submitted, -> { where(submitted: true) }
  scope :active, -> { where(active: true) }
  # Diaper changes happen during naps and nights, so they never count as overlaps.
  scope :occupying_time, -> { where.not(run_type: "diaper") }
  # Runs that share time with [range_start, range_end]. Touching edges and
  # instant bottle feedings at a boundary don't count.
  scope :overlapping, lambda { |range_start, range_end|
    where("start_time < ? AND end_time > ?", range_end, range_start)
      .or(where("start_time > ? AND start_time < ? AND start_time = end_time", range_start, range_end))
  }

  validates :start_time, presence: true
  validates :end_time, :duration, presence: true, if: :submitted?
  validate :submitted_must_be_true_when_completed, if: -> { end_time.present? && duration.present? }
  # Allow ~1 minute skew so "now" presses are not rejected.
  validate :start_time_must_not_be_in_the_future, if: -> { start_time.present? }
  # end_time must be after start_time for sleep/nursing; bottle feedings may use
  # end_time == start_time (duration 0 instant events).
  validate :end_time_must_be_after_start_time, if: -> { start_time.present? && end_time.present? }
  validate :paused_only_when_not_submitted
  # A baby can only sleep or feed at one time, so finished runs can't overlap.
  validate :must_not_overlap_other_finished_runs, if: -> { submitted? && start_time.present? && end_time.present? && !diaper? }
  # Moving the start of a timer that is still going: same rule, up to its end
  # (paused) or now (running).
  validate :running_start_must_not_overlap_finished_runs,
           if: -> { !submitted? && persisted? && start_time.present? && will_save_change_to_start_time? && !diaper? }
  validate :metadata_must_be_hash
  validate :baby_must_belong_to_user

  before_validation :assign_default_baby

  before_create :deactivate_previous_active_run, unless: :bottle_submitted_on_create?
  before_save :clear_active_when_completed

  def bottle_submitted_on_create?
    instant? && submitted? && !persisted?
  end

  def instant?
    INSTANT_RUN_TYPES.include?(run_type)
  end

  # Short human description used in overlap errors, in the user's time zone.
  def overlap_description
    zone = ActiveSupport::TimeZone[user&.time_zone.presence || "UTC"] || Time.zone
    local_start = start_time.in_time_zone(zone)
    local_end = end_time.in_time_zone(zone)
    start_label = local_start.strftime("%b %-d, %-l:%M %p")
    end_label = local_end.strftime(local_end.to_date == local_start.to_date ? "%-l:%M %p" : "%b %-d, %-l:%M %p")

    case run_type
    when "bottle"
      "a bottle feeding at #{start_label}"
    when "diaper"
      "a diaper change at #{start_label}"
    when "nursing_left", "nursing_right"
      "a nursing session from #{start_label} to #{end_label}"
    else
      "a sleep from #{start_label} to #{end_label}"
    end
  end

  private

  # Runs created through the user (older callers, seeds, tests) land on the
  # account's first baby.
  def assign_default_baby
    self.user ||= baby&.user
    self.baby ||= user&.primary_baby if user
  end

  def baby_must_belong_to_user
    return unless baby && user
    return if baby.user_id == user.id

    errors.add(:baby, "must belong to the same account")
  end

  def deactivate_previous_active_run
    return unless user

    user.transaction do
      previous = user.timer_runs.active.lock.first
      next unless previous

      attrs = { active: false }
      attrs[:end_time] = Time.current if previous.end_time.nil?
      previous.update!(attrs)
    end

    self.active = true
  end

  def clear_active_when_completed
    self.active = false if submitted?
  end

  def paused_only_when_not_submitted
    return unless paused? && submitted?

    errors.add(:paused, "cannot be true when submitted")
  end

  def submitted_must_be_true_when_completed
    return if submitted?

    errors.add(:submitted, "must be true when end_time and duration are set")
  end

  def start_time_must_not_be_in_the_future
    return if start_time <= Time.current + 1.minute

    errors.add(:start_time, "cannot be in the future")
  end

  def end_time_must_be_after_start_time
    return if instant? && end_time == start_time
    return if end_time > start_time

    errors.add(:end_time, "must be after start time")
  end

  # Overlaps are per baby: twins can nap at the same time.
  def must_not_overlap_other_finished_runs
    add_overlap_error(first_finished_run_overlapping(start_time, end_time))
  end

  def running_start_must_not_overlap_finished_runs
    add_overlap_error(first_finished_run_overlapping(start_time, end_time || Time.current))
  end

  def first_finished_run_overlapping(range_start, range_end)
    return unless user

    siblings = baby_id ? TimerRun.where(baby_id: baby_id) : user.timer_runs.where(baby_id: nil)
    siblings.submitted.occupying_time.where.not(id: id)
      .overlapping(range_start, range_end)
      .order(:start_time)
      .first
  end

  def add_overlap_error(conflict)
    return unless conflict

    errors.add(:base, "This overlaps #{conflict.overlap_description}. A baby can only sleep or feed at one time.")
  end

  def metadata_must_be_hash
    return if metadata.is_a?(Hash)

    errors.add(:metadata, "must be a hash")
  end
end
