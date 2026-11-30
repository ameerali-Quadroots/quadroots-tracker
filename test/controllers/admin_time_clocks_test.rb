require "test_helper"

class AdminTimeClocksTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    Permission.sync_catalogue!
    @admin = admin_users(:one)
    @admin.update!(access_role: Role.create!(name: "Super Admin", scope: "admin", rank: 100, system: true))
    @user = users(:exec_web_a) # 6 PM shift
    sign_in @admin
  end

  def add(attrs = {}, path = admin_time_clocks_path)
    post path, params: { time_clock: { user_id: @user.id, clock_in: "2026-09-07T18:00",
                                       clock_out: "2026-09-08T03:00" }.merge(attrs) }
  end

  def refused(message, attrs = {})
    assert_no_difference(["TimeClock.count", "Break.count"]) { add(attrs) }
    assert_select "form#new_time_clock"
    assert_match message, CGI.unescapeHTML(response.body)
  end

  def meal(from, to)
    { breaks_attributes: { "0" => { break_type: "Meal Break - 40 Minutes", break_in: from, break_out: to } } }
  end

  test "a super admin sees the button and the form" do
    get admin_time_clocks_path
    assert_select "a[href='#{new_admin_time_clock_path}']", text: "Add Timesheet", count: 1

    get new_admin_time_clock_path
    assert_response :success
    assert_select "select[name='time_clock[user_id]']"
    assert_select "input[type=time][name='time_clock[manual_shift_start]']"
  end

  test "from an employee's timesheets that employee is preselected and the entry saves" do
    get admin_employee_time_clocks_path(@user)
    assert_select "a[href='#{new_admin_employee_time_clock_path(@user)}']", text: "Add Timesheet"

    get new_admin_employee_time_clock_path(@user)
    assert_response :success
    assert_select "select[name='time_clock[user_id]'] option[selected][value='#{@user.id}']"

    assert_difference("@user.time_clocks.count") { add({}, admin_employee_time_clocks_path(@user)) }
    follow_redirect!
    assert_response :success
  end

  test "adding works out status, totals, state and shift start" do
    add({ clock_in: "2026-09-07T18:30" }.merge(meal("2026-09-07T21:00", "2026-09-07T21:40")))

    tc = @user.time_clocks.sole
    assert_redirected_to admin_time_clock_path(tc)
    assert_equal "late", tc.status
    assert_equal "off", tc.current_state
    assert_equal 40.minutes.to_i, tc.break_duration
    assert_equal (8.hours + 30.minutes - 40.minutes).to_i, tc.total_duration
    assert_equal Time.zone.local(2026, 9, 7, 18, 0), tc.shift_start_at
    assert_nil tc.clock_in_corrected_at
  end

  test "a clock-in after midnight belongs to the previous day's shift" do
    add(clock_in: "2026-09-08T00:30")
    assert_equal Date.new(2026, 9, 7), @user.time_clocks.sole.shift_date
  end

  test "the status can be chosen" do
    add(clock_in: "2026-09-07T18:30", status: "on_time")
    assert_equal "on_time", @user.time_clocks.sole.status
  end

  test "a different shift start on that day is respected" do
    @user.update!(shift_time: "20:00")
    add(manual_shift_start: "18:00")

    tc = @user.time_clocks.sole
    assert_equal "on_time", tc.status
    assert_equal Date.new(2026, 9, 7), tc.shift_date
    assert_equal 18, tc.shift_start_at.hour
  end

  test "typed totals and state are ignored" do
    add(total_duration: 1, current_state: "working")
    assert_equal 9.hours.to_i, @user.time_clocks.sole.total_duration
    assert_equal "off", @user.time_clocks.sole.current_state
  end

  test "missing and impossible values are refused" do
    refused(/must exist/, user_id: "")
    refused(/can't be blank/, clock_in: "")
    refused(/must be after the clock in/, clock_out: "2026-09-07T17:00")
    refused(/within 24 hours/, clock_out: "2026-09-09T18:00")
    refused(/shift has already ended/, clock_out: "")
    refused(/outside the shift/, clock_in: "2026-09-07T10:00", clock_out: "2026-09-07T16:00")
    refused(/must be a time/, manual_shift_start: "25:00")
    refused(/is not included/, status: "bogus")
  end

  test "times in the future are refused" do
    travel_to Time.zone.local(2026, 9, 7, 17, 0) do
      refused(/cannot be in the future/)
    end
  end

  test "a running shift can be added without a clock out" do
    travel_to Time.zone.local(2026, 9, 7, 22, 0) do
      add(clock_out: "")
      tc = @user.time_clocks.sole
      assert_nil tc.clock_out
      assert_nil tc.total_duration
      assert_equal "working", tc.current_state
    end
  end

  test "bad breaks are refused" do
    refused(/start and an end/, meal("2026-09-07T21:00", ""))
    refused(/must end after it starts/, meal("2026-09-07T21:00", "2026-09-07T20:00"))
    refused(/between the clock in and the clock out/, meal("2026-09-08T02:30", "2026-09-08T04:00"))
  end

  test "a second timesheet for the same shift day is refused" do
    add
    refused(/already has a timesheet for 07 Sep 2026/, clock_in: "2026-09-08T01:00")
  end

  test "times overlapping another day's timesheet are refused" do
    add(clock_in: "2026-09-08T18:00", clock_out: "2026-09-09T03:00")
    refused(/overlap another timesheet/, clock_in: "2026-09-07T22:00", clock_out: "2026-09-08T20:00")
  end

  test "a refused form keeps the automatic status" do
    refused(/must be after/, clock_out: "2026-09-07T17:00")
    assert_select "#time_clock_status option[selected]", count: 0
  end

  test "other admins cannot add, even with every time clock permission" do
    role = Role.create!(name: "HR Officer", scope: "admin", rank: 10)
    Permission::ACTIONS.each { |a| role.permissions << Permission.find_by!(key: "time_clock.#{a}") }
    @admin.update!(access_role: role, org_department: departments(:web))

    get admin_time_clocks_path
    assert_response :success
    assert_select "a[href='#{new_admin_time_clock_path}']", count: 0

    get new_admin_time_clock_path
    assert_response :redirect
    assert_no_difference("TimeClock.count") { add }
    assert_response :redirect
  end

  test "editing still works, and can add a break with its type" do
    add
    tc = @user.time_clocks.sole

    get edit_admin_time_clock_path(tc)
    assert_response :success
    patch admin_time_clock_path(tc), params: { time_clock: { status: "late" }.merge(meal("2026-09-07T21:00", "2026-09-07T21:40")) }

    assert_equal "late", tc.reload.status
    assert_equal "Meal Break - 40 Minutes", tc.breaks.sole.break_type
  end
end
