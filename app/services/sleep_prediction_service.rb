# frozen_string_literal: true

class SleepPredictionService
  DEFAULT_DAY_START_MINUTES = User::DEFAULT_DAY_START_MINUTES
  DEFAULT_DAY_END_MINUTES = User::DEFAULT_DAY_END_MINUTES
  FULL_DAY_WAKE_WINDOW = :full_day

  STATUSES = %w[
    next_nap
    currently_napping
    currently_sleeping
    bedtime
    needs_birthdate
    newborn
  ].freeze

  # After bedtime + 2h and before wake − 2h, do not suggest a next sleep clock time.
  OVERNIGHT_QUIET_BUFFER_MINUTES = 120

  # A nap that has not started stays the prediction (shown as overdue) for this
  # long past its time before it counts as missed.
  MISSED_NAP_GRACE_MINUTES = 20

  AGE_SCHEDULES = [
    {
      age: 0..1,
      variants: [
        { naps: 4, wake_window_minutes: 50, nap_length_minutes: 70 },
        { naps: 5, wake_window_minutes: 50, nap_length_minutes: 70 },
        { naps: 6, wake_window_minutes: 50, nap_length_minutes: 70 }
      ]
    },
    {
      age: 2..3,
      variants: [
        { naps: 4, wake_window_minutes: 80, nap_length_minutes: 55 },
        { naps: 5, wake_window_minutes: 80, nap_length_minutes: 55 }
      ]
    },
    {
      age: 4..5,
      variants: [
        { naps: 3, wake_window_minutes: 110, nap_length_minutes: 75 },
        { naps: 4, wake_window_minutes: 90, nap_length_minutes: 50 }
      ]
    },
    {
      age: 6..7,
      variants: [
        { naps: 3, wake_window_minutes: 150, nap_length_minutes: 60 }
      ]
    },
    {
      age: 8..10,
      variants: [
        { naps: 2, wake_window_minutes: 180, nap_length_minutes: 90 },
        { naps: 3, wake_window_minutes: 150, nap_length_minutes: 60 }
      ]
    },
    {
      age: 11..13,
      variants: [
        { naps: 2, wake_window_minutes: 210, nap_length_minutes: 90 }
      ]
    },
    {
      age: 14..18,
      variants: [
        { naps: 1, wake_window_minutes: 300, nap_length_minutes: 120 },
        { naps: 2, wake_window_minutes: 240, nap_length_minutes: 75 }
      ]
    },
    {
      # The source ranges overlap at 24 months. Treat the exact boundary as
      # the start of the older 2-3 year group.
      age: 19..23,
      variants: [
        { naps: 1, wake_window_minutes: 330, nap_length_minutes: 120 }
      ]
    },
    {
      age: 24..35,
      variants: [
        { naps: 1, wake_window_minutes: 330, nap_length_minutes: 90 }
      ]
    },
    {
      age: 36..60,
      variants: [
        { naps: 0, wake_window_minutes: FULL_DAY_WAKE_WINDOW, nap_length_minutes: 0 },
        { naps: 1, wake_window_minutes: 360, nap_length_minutes: 75 }
      ]
    }
  ].freeze

  # `baby` may also be a User, in which case its first baby is used.
  def initialize(baby, submitted_runs: nil, active_run: :not_provided, now: Time.current)
    @baby = baby.is_a?(User) ? baby.primary_baby : baby
    @user = @baby.user
    @submitted_runs = submitted_runs
    @active_run_param = active_run
    @time_zone = Time.find_zone(@user.time_zone) || Time.zone
    @now = now.in_time_zone(@time_zone)
    @today = @now.to_date
  end

  def predict(nap_count: nil)
    resolved_nap_count = normalize_daily_nap_count(nap_count || @baby.daily_nap_count)

    return needs_birthdate_result(nap_count: resolved_nap_count) unless @baby.birthdate.present?

    schedule = schedule_for_user_day(baby_age_in_months, resolved_nap_count)

    active_sleep = active_sleeping_run
    if active_sleep
      return active_sleep_result(active_sleep, nap_count: resolved_nap_count, schedule: schedule)
    end

    naps_today = naps_completed_today

    # Newborns nap on demand: no clock time to predict yet.
    if @baby.newborn?(@today)
      return newborn_result(nap_count: resolved_nap_count, naps_today: naps_today, schedule: schedule)
    end

    if in_overnight_quiet_window?
      return bedtime_without_time_result(
        nap_count: resolved_nap_count,
        naps_today: naps_today,
        schedule: schedule
      )
    end

    if resolved_nap_count.zero? || naps_today >= resolved_nap_count
      return bedtime_result(nap_count: resolved_nap_count, naps_today: naps_today, schedule: schedule)
    end

    if last_wake_time.nil?
      return schedule_from_day_window(
        nap_count: resolved_nap_count,
        naps_today: naps_today,
        schedule: schedule
      )
    end

    wake_minutes = schedule[:wake_window_minutes]
    predicted_at = effective_wake + wake_minutes.minutes

    # A missed nap should not leave a stale clock time on screen.
    if predicted_at < missed_nap_cutoff
      predicted_at = next_open_nap_slot(
        predicted_at,
        schedule: schedule,
        remaining_naps: resolved_nap_count - naps_today
      )
      if predicted_at.nil?
        return bedtime_result(
          nap_count: resolved_nap_count,
          naps_today: naps_today,
          schedule: schedule,
          at_day_end: true
        )
      end
    end

    # Do not schedule another nap at/after the user's day-end cutoff.
    if on_or_after_day_end?(predicted_at)
      return bedtime_result(nap_count: resolved_nap_count, naps_today: naps_today, schedule: schedule)
    end

    build_result(
      status: "next_nap",
      predicted_at: predicted_at,
      wake_window_minutes: wake_minutes,
      nap_length_minutes: schedule[:nap_length_minutes],
      naps_today: naps_today,
      daily_nap_count: resolved_nap_count
    )
  end

  def predict_with_range
    alt = normalized_daily_nap_count_alt
    primary = predict
    payload = primary.merge(daily_nap_count_alt: alt)
    return payload if alt.nil?

    payload.merge(
      range_predictions: [
        predict(nap_count: primary[:daily_nap_count]),
        predict(nap_count: alt)
      ]
    )
  end

  def self.baby_age_in_months(birthdate, today = Date.current)
    months = ((today.year - birthdate.year) * 12) + (today.month - birthdate.month)
    months -= 1 if today.day < birthdate.day
    [ months, 0 ].max
  end

  def self.schedule_for(age_months, nap_count)
    group = AGE_SCHEDULES.find { |entry| entry[:age].cover?(age_months) } || AGE_SCHEDULES.last
    variants = group[:variants]
    exact = variants.find { |variant| variant[:naps] == nap_count }
    return exact if exact

    variants.min_by { |variant| (variant[:naps] - nap_count).abs }
  end

  def self.night_sleep?(
    timer_run,
    day_start_minutes: DEFAULT_DAY_START_MINUTES,
    day_end_minutes: DEFAULT_DAY_END_MINUTES,
    time_zone: Time.zone
  )
    local = timer_run.start_time.in_time_zone(time_zone)
    minutes = (local.hour * 60) + local.min
    minutes < day_start_minutes || minutes >= day_end_minutes
  end

  private

  def baby_age_in_months
    self.class.baby_age_in_months(@baby.birthdate, @today)
  end

  def normalize_daily_nap_count(count)
    value = count.to_i
    return 3 if value.negative? || value > 6

    value
  end

  def normalized_daily_nap_count_alt
    alt = @baby.daily_nap_count_alt
    return nil if alt.nil?

    lower = normalize_daily_nap_count(@baby.daily_nap_count)
    upper = alt.to_i
    return upper if User::ALLOWED_NAP_COUNT_RANGES.include?([ lower, upper ])

    nil
  end

  def day_start_minutes
    value = @baby.day_start_minutes
    return DEFAULT_DAY_START_MINUTES if value.nil?

    value
  end

  def day_end_minutes
    value = @baby.day_end_minutes
    return DEFAULT_DAY_END_MINUTES if value.nil?

    value
  end

  def day_start_today
    @now.beginning_of_day + day_start_minutes.minutes
  end

  def day_end_today
    @now.beginning_of_day + day_end_minutes.minutes
  end

  def schedule_for_user_day(age_months, nap_count)
    schedule = self.class.schedule_for(age_months, nap_count)
    return schedule unless schedule[:wake_window_minutes] == FULL_DAY_WAKE_WINDOW

    schedule.merge(wake_window_minutes: day_end_minutes - day_start_minutes)
  end

  def on_or_after_day_end?(time)
    time.in_time_zone >= day_end_today
  end

  def overnight_quiet_window
    if @now >= day_end_today
      quiet_start = day_end_today + OVERNIGHT_QUIET_BUFFER_MINUTES.minutes
      quiet_end = (day_start_today + 1.day) - OVERNIGHT_QUIET_BUFFER_MINUTES.minutes
    else
      quiet_start = (day_end_today - 1.day) + OVERNIGHT_QUIET_BUFFER_MINUTES.minutes
      quiet_end = day_start_today - OVERNIGHT_QUIET_BUFFER_MINUTES.minutes
    end

    [ quiet_start, quiet_end ]
  end

  def in_overnight_quiet_window?
    quiet_start, quiet_end = overnight_quiet_window
    return false if quiet_start >= quiet_end

    @now >= quiet_start && @now < quiet_end
  end

  def effective_wake
    wake = last_wake_time
    # A morning wake before the day window is still the end of night sleep.
    # Only fall back to day start when no sleep has ended today.
    return day_start_today if wake.nil? || wake.to_date < @today

    wake
  end

  def ideal_nap_start_times(nap_count, schedule)
    return [] if nap_count.zero?

    wake_minutes = schedule[:wake_window_minutes]
    nap_length = schedule[:nap_length_minutes]
    times = []
    cursor = day_start_today

    nap_count.times do
      start_time = cursor + wake_minutes.minutes
      break if on_or_after_day_end?(start_time)

      times << start_time
      cursor = start_time + nap_length.minutes
    end

    times
  end

  def schedule_from_day_window(nap_count:, naps_today:, schedule:)
    if @now >= day_end_today
      return bedtime_result(nap_count: nap_count, naps_today: naps_today, schedule: schedule)
    end

    times = ideal_nap_start_times(nap_count, schedule)
    next_time = times.find { |time| time >= missed_nap_cutoff }
    if next_time.nil?
      return bedtime_result(nap_count: nap_count, naps_today: naps_today, schedule: schedule)
    end

    build_result(
      status: "next_nap",
      predicted_at: next_time,
      wake_window_minutes: schedule[:wake_window_minutes],
      nap_length_minutes: schedule[:nap_length_minutes],
      naps_today: naps_today,
      daily_nap_count: nap_count
    )
  end

  # Nap times before this have been missed; later ones are upcoming or overdue.
  def missed_nap_cutoff
    @now - MISSED_NAP_GRACE_MINUTES.minutes
  end

  # Steps a missed nap forward by whole wake-window + nap cycles, using up one
  # of the remaining naps per step. Returns nil when no slot is left today.
  def next_open_nap_slot(missed_at, schedule:, remaining_naps:)
    cycle = (schedule[:wake_window_minutes] + schedule[:nap_length_minutes]).minutes
    slot = missed_at

    (remaining_naps - 1).times do
      slot += cycle
      return nil if on_or_after_day_end?(slot)
      return slot if slot >= missed_nap_cutoff
    end

    nil
  end

  def bedtime_result(nap_count:, naps_today:, schedule:, at_day_end: false)
    wake_minutes = schedule[:wake_window_minutes]
    predicted_at = if at_day_end || nap_count.zero? || last_wake_time.nil?
                     day_end_today
    else
                     effective_wake + wake_minutes.minutes
    end
    predicted_at = day_end_today if predicted_at > day_end_today

    build_result(
      status: "bedtime",
      predicted_at: predicted_at,
      wake_window_minutes: wake_minutes,
      nap_length_minutes: schedule[:nap_length_minutes],
      naps_today: naps_today,
      daily_nap_count: nap_count
    )
  end

  def bedtime_without_time_result(nap_count:, naps_today:, schedule:)
    build_result(
      status: "bedtime",
      predicted_at: nil,
      wake_window_minutes: schedule[:wake_window_minutes],
      nap_length_minutes: schedule[:nap_length_minutes],
      naps_today: naps_today,
      daily_nap_count: nap_count
    )
  end

  def sleeping_runs
    @sleeping_runs ||= if @submitted_runs
                         Array(@submitted_runs)
    else
                         @baby.timer_runs
                           .submitted
                           .where(run_type: TimerRun.run_types[:sleeping])
                           .order(end_time: :desc)
                           .to_a
    end
  end

  def active_sleeping_run
    if @active_run_param != :not_provided
      @active_run_param
    else
      @baby.timer_runs.active.where(run_type: TimerRun.run_types[:sleeping]).first
    end
  end

  def naps_completed_today
    sleeping_runs.count do |run|
      next false unless run.start_time && run.end_time

      end_date = run.end_time.in_time_zone(@time_zone).to_date
      start_date = run.start_time.in_time_zone(@time_zone).to_date
      end_date == @today && start_date == @today
    end
  end

  def last_wake_time
    candidates = sleeping_runs
      .select { |run| run.end_time.present? }
      .sort_by { |run| run.end_time }
      .reverse

    ending_today = candidates.find do |run|
      run.end_time.in_time_zone(@time_zone).to_date == @today
    end
    wake = ending_today&.end_time || candidates.first&.end_time
    wake&.in_time_zone(@time_zone)
  end

  def active_sleep_result(active_sleep, nap_count:, schedule:)
    status = if self.class.night_sleep?(
                active_sleep,
                day_start_minutes: day_start_minutes,
                day_end_minutes: day_end_minutes,
                time_zone: @time_zone
              )
               "currently_sleeping"
    else
               "currently_napping"
    end
    elapsed_minutes = ((@now - active_sleep.start_time.in_time_zone(@time_zone)) / 60).floor

    build_result(
      status: status,
      predicted_at: nil,
      wake_window_minutes: nil,
      nap_length_minutes: schedule[:nap_length_minutes],
      naps_today: naps_completed_today,
      daily_nap_count: nap_count,
      active_sleep: {
        start_time: active_sleep.start_time.iso8601,
        elapsed_minutes: elapsed_minutes
      }
    )
  end

  def needs_birthdate_result(nap_count:)
    build_result(
      status: "needs_birthdate",
      predicted_at: nil,
      wake_window_minutes: nil,
      nap_length_minutes: nil,
      naps_today: 0,
      daily_nap_count: nap_count,
      active_sleep: nil
    )
  end

  def newborn_result(nap_count:, naps_today:, schedule:)
    build_result(
      status: "newborn",
      predicted_at: nil,
      wake_window_minutes: nil,
      nap_length_minutes: schedule[:nap_length_minutes],
      naps_today: naps_today,
      daily_nap_count: nap_count
    )
  end

  def build_result(status:, predicted_at:, wake_window_minutes:, nap_length_minutes:, naps_today:, daily_nap_count:, active_sleep: nil)
    {
      status: status,
      predicted_at: predicted_at&.iso8601,
      wake_window_minutes: wake_window_minutes,
      nap_length_minutes: nap_length_minutes,
      naps_today: naps_today,
      daily_nap_count: daily_nap_count,
      active_sleep: active_sleep
    }
  end
end
