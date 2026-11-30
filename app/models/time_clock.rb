class TimeClock < ApplicationRecord
  include ManualEntry

  # How long a shift runs from its start: 8 PM to 5 AM, 8:30 PM to 5:30 AM.
  SHIFT_LENGTH = 9.hours

  belongs_to :employee, class_name: "User", foreign_key: "user_id"
  # Always in the order they were taken. Without an explicit order, "last" on
  # an already-loaded association is whatever order the database happened to
  # return - which is how an open break once went unnoticed (see #on_break?).
  has_many :breaks, -> { order(:break_in, :id) }, dependent: :destroy
  has_many :edit_requests

  accepts_nested_attributes_for :breaks, allow_destroy: true

  # Clocking in more than this long after the shift start counts as late.
  LATE_AFTER = 1.minute

  before_save :store_shift_start, if: -> { clock_in.present? && (shift_start_at.blank? || will_save_change_to_clock_in?) }

  # def break_duration
  #   breaks.sum do |b|
  #     if b.break_in.present? && b.break_out.present?
  #       (b.break_out - b.break_in) / 60
  #     else
  #       0
  #     end
  #   end.round
  # end

  def calculate_total_duration
  return if clock_in.blank? || clock_out.blank?

  worked_seconds = (clock_out - clock_in).to_i - total_break_seconds
  self.total_duration = [worked_seconds, 0].max
end


def duration_in_hours
  return nil if clock_out.blank? || clock_in.blank?

  ([(clock_out - clock_in).to_i - total_break_seconds, 0].max / 3600.0).round(2)
end

  def formatted_duration(seconds)
    return "N/A" if seconds.blank? || seconds <= 0
  
    seconds = seconds.to_i  # ensure integer
    hours = seconds / 3600
    minutes = (seconds % 3600) / 60
    "#{hours}h #{minutes}m"
  end

  # On a break whenever ANY break is still open - not "when the newest row is
  # open". The two differ as soon as the rows are not in the order you expect,
  # and getting it wrong shows "Take Break" to someone already on a break, who
  # then starts another.
  def on_break?
    open_breaks.any?
  end

  # The break that is running now (the most recently started, if a bad state
  # left more than one open).
  def current_break
    open_breaks.max_by { |b| [b.break_in, b.id] }
  end

  # Breaks the employee started but never ended. Iterate the loaded association
  # (no extra query) instead of breaks.where(...)
  def open_breaks
    breaks.select { |b| b.break_in.present? && b.break_out.blank? }
  end

  # Ends the shift. Any break the employee forgot to end is closed at the same
  # moment - otherwise the break row stays open forever, on_break? never flips
  # back and every later duration calculation ignores that break entirely.
  # Used by manual clock out and by AutoClockJob at the end of the shift.
  #
  # Task timers stop here too, and outside the transaction: the shift is closed
  # either way, so a task that refuses to pause is logged rather than allowed to
  # roll back a clock-out the employee has already been told succeeded.
  def close_out!(at: Time.zone.now)
    transaction do
      open_breaks.each { |b| b.update!(break_out: [at, b.break_in].max) }

      break_seconds = total_break_seconds

      update!(
        clock_out: at,
        total_duration: [(at - clock_in).to_i - break_seconds, 0].max,
        break_duration: break_seconds,
        current_state: "off"
      )
    end

    TaskBreakSync.pause_for_clock_out(employee)
  end


  # Completed break seconds, excluding meetings (paid time).
  # Iterate the loaded association (no extra query) instead of breaks.where(...)
  def total_break_seconds
    intervals = breaks.filter_map do |b|
      next if b.break_type.blank? || b.meeting?
      next if b.break_in.blank? || b.break_out.blank? || b.break_out <= b.break_in

      [b.break_in, b.break_out]
    end.sort

    # Overlapping breaks are one stretch of time away from work, so they are
    # merged before being measured. Two breaks covering the same half hour are
    # half an hour off, not an hour.
    merged = intervals.each_with_object([]) do |(from, to), spans|
      if spans.any? && from <= spans.last[1]
        spans.last[1] = [spans.last[1], to].max
      else
        spans << [from, to]
      end
    end

    merged.sum { |from, to| (to - from).to_i }
  end




  def formatted_break_duration
    seconds = total_break_seconds
    return "N/A" if seconds.blank? || seconds <= 0
    hours = seconds / 3600
    minutes = (seconds % 3600) / 60
    "#{hours}h #{minutes}m"
  end

  def live_working_duration
  return total_duration if clock_out.present?

  now = Time.zone.now

  break_seconds = breaks.sum do |br|
    next 0 if br.break_type.blank? || br.meeting?
    next 0 if br.break_in.blank?

    (br.break_out || now) - br.break_in
  end

  (now - clock_in - break_seconds).to_i
end

def calculate_downtime(now = Time.current)
  downtime_seconds = 0

  if respond_to?(:breaks) && breaks.any?
    downtime_seconds = breaks.sum do |br|
      next 0 unless br.break_type == "Downtime"

      (br.break_out || now) - br.break_in
    end
  end

  # convert to hours and minutes
  hours   = downtime_seconds.to_i / 3600
  minutes = (downtime_seconds.to_i % 3600) / 60

  format("%02d:%02d", hours, minutes) # => "HH:MM"
end



  # The datetime the employee's shift was supposed to start for this record.
  # Fixed when the row is saved (shift_start_at), so changing the employee's
  # shift_time later - a seasonal move from 6 PM to 8 PM, say - does not shift
  # past records onto another day. Rows without a stored value fall back to the
  # employee's current shift_time (defaults to 18:00).
  def shift_start
    return nil if clock_in.blank?

    shift_start_at || shift_start_for(employee&.shift_time)
  end

  # The shift start for this clock-in, given the time of day the shift begins.
  def shift_start_for(time_of_day)
    return nil if clock_in.blank?

    st = time_of_day || Time.zone.parse("18:00")
    candidate = clock_in.change(hour: st.hour, min: st.min, sec: 0)
    # Overnight shift: clocked in in the early morning belongs to the previous day's shift
    candidate -= 1.day if clock_in < candidate - 1.hour
    candidate
  end

  # A corrected clock-in keeps the start time the shift already had; only a
  # brand new row takes the employee's current shift_time.
  def store_shift_start
    self.shift_start_at = shift_start_for(shift_start_at || employee&.shift_time)
  end

  # When this shift is due to end: the employee's current shift_time plus
  # SHIFT_LENGTH. The current shift_time, not the stored shift_start_at, because
  # only open shifts need it and a shift moved tonight should end at the new time.
  def scheduled_clock_out
    start = shift_start_for(employee&.shift_time)
    start && start + SHIFT_LENGTH
  end

  # The calendar day this shift belongs to: the day it was due to start. The
  # shift runs from the evening into the early morning, so a clock-in at
  # 00:30 belongs to the previous day. Group, chart and count by this, never by
  # clock_in.to_date.
  def shift_date
    shift_start&.to_date
  end

  # The shift day a moment falls in for this user: at 01:00 it is still
  # yesterday's shift.
  def self.shift_date_at(time, user)
    new(employee: user, clock_in: time).shift_date
  end

  # Shifts belonging to the given dates (a Date range), as an Array. Looks half
  # a day past the end of the range for clock-ins after midnight, then keeps
  # only the rows whose shift really falls inside it - which also drops the
  # early hours of the first day, since those belong to the day before.
  def self.on_shift_dates(dates)
    from = dates.begin.in_time_zone.beginning_of_day
    to   = (dates.end + 1).in_time_zone.beginning_of_day + 12.hours
    where(clock_in: from..to).includes(:employee).select { |tc| dates.cover?(tc.shift_date) }
  end

  # "late" or "on_time" for the current clock_in.
  def computed_status
    return nil if clock_in.blank? || shift_start.blank?

    clock_in > shift_start + LATE_AFTER ? "late" : "on_time"
  end

  # The clock-in was moved by an approved "Clock tower not working" request.
  # The status still says on_time/late (so counts and rates are unchanged);
  # this only lets the timesheets flag it as corrected.
  def corrected?
    clock_in_corrected_at.present?
  end

  # How many whole minutes late the employee clocked in (0 if on time / early).
  def late_minutes
    return 0 if clock_in.blank? || shift_start.blank?

    minutes = ((clock_in - shift_start) / 60).to_i
    minutes.positive? ? minutes : 0
  end

  # Completed break seconds grouped by break_type, e.g. { "Namaz Break" => 600 }
  def break_seconds_by_type
    breaks.each_with_object(Hash.new(0)) do |b, acc|
      next if b.break_in.blank? || b.break_out.blank?

      acc[b.break_type] += (b.break_out - b.break_in).to_i
    end
  end

  def self.ransackable_attributes(auth_object = nil)
    %w[
      id
      user_id
      clock_in
      clock_out
      total_duration
      status
      current_state
      created_at
      updated_at
    ]
  end

  def self.ransackable_associations(auth_object = nil)
    %w[employee breaks]
  end

end
