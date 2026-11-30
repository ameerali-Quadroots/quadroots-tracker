# Adding a timesheet by hand (admin panel, super admin only) for someone who
# could not clock in. #save_manual_entry checks what the clock-in button would
# have guaranteed, and fills in what it would have filled in. The checks apply
# only there: normal clock-ins and edits of existing timesheets never run them.
module ManualEntry
  extend ActiveSupport::Concern

  MAX_LENGTH = 24.hours
  STATUSES = %w[on_time late].freeze

  included do
    # Time of day ("20:00") the shift started, when it is not the employee's
    # current shift time - e.g. a day before a seasonal shift change.
    attr_accessor :manual_shift_start

    with_options on: :manual_entry do
      before_validation :assign_manual_shift_start
      validates :clock_in, presence: true
      validates :status, inclusion: { in: STATUSES }, allow_blank: true
      validate :manual_times_possible
      validate :manual_clock_in_within_shift
      validate :manual_entry_not_duplicate
      validate :manual_breaks_within_shift
    end
  end

  # Returns false, with errors, when the entry is not valid. A blank status is
  # worked out from the clock-in.
  def save_manual_entry
    transaction do
      # Two submits for the same employee take turns, so the second one sees
      # the timesheet the first one added.
      User.lock.find_by(id: user_id)
      next false unless valid?(:manual_entry)

      self.status = computed_status if status.blank?
      self.current_state = clock_out.present? ? "off" : "working"
      self.break_duration = total_break_seconds if clock_out.present?
      calculate_total_duration
      save!(validate: false)
    end
  end

  private

  def assign_manual_shift_start
    return if clock_in.blank? || employee.nil?

    self.shift_start_at = shift_start_for(manual_shift_time || employee.shift_time)
  end

  def manual_shift_time
    match = /\A([01]?\d|2[0-3]):([0-5]\d)\z/.match(manual_shift_start.to_s.strip)
    match && Time.zone.local(2000, 1, 1, match[1].to_i, match[2].to_i)
  end

  def manual_times_possible
    if manual_shift_start.present? && manual_shift_time.nil?
      errors.add(:manual_shift_start, "must be a time such as 20:00")
    end
    return if clock_in.blank?

    now = Time.current
    errors.add(:clock_in, "cannot be in the future") if clock_in > now

    if clock_out.present?
      errors.add(:clock_out, "cannot be in the future") if clock_out > now
      errors.add(:clock_out, "must be after the clock in") if clock_out <= clock_in
      errors.add(:clock_out, "must be within 24 hours of the clock in") if clock_out > clock_in + MAX_LENGTH
    elsif shift_start && shift_start + TimeClock::SHIFT_LENGTH <= now
      errors.add(:clock_out, "is required because this shift has already ended")
    end
  end

  def manual_clock_in_within_shift
    return if clock_in.blank? || employee.nil? || clock_in <= shift_start + TimeClock::SHIFT_LENGTH

    errors.add(:clock_in, "is outside the shift that starts at #{shift_start.strftime('%I:%M %p')}. " \
                          "Check the date and time, or change the shift start")
  end

  def manual_entry_not_duplicate
    return if clock_in.blank? || employee.nil?

    others = TimeClock.where(user_id: user_id)
    if others.on_shift_dates(shift_date..shift_date).any?
      errors.add(:base, "#{employee.name.to_s.strip} already has a timesheet for " \
                        "#{shift_date.strftime('%d %b %Y')}. Edit that one instead.")
    elsif others.where("clock_in < ? AND (clock_out IS NULL OR clock_out > ?)", clock_out || Time.current, clock_in).exists?
      errors.add(:base, "These times overlap another timesheet of #{employee.name.to_s.strip}.")
    end
  end

  def manual_breaks_within_shift
    latest = clock_out || Time.current
    problems = breaks.reject(&:marked_for_destruction?).filter_map do |b|
      if b.break_in.blank? || b.break_out.blank?
        "Every break needs a start and an end."
      elsif b.break_out <= b.break_in
        "A break must end after it starts."
      elsif clock_in.present? && (b.break_in < clock_in || b.break_out > latest)
        "Breaks must fall between the clock in and the clock out."
      end
    end
    problems.uniq.each { |problem| errors.add(:base, problem) }
  end
end
