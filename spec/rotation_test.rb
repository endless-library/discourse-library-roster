# frozen_string_literal: true

require "minitest/autorun"
require "date"
require_relative "../lib/library_roster"

module Discourse
  class InvalidAccess < StandardError; end unless defined?(InvalidAccess)
  class InvalidParameters < StandardError; end unless defined?(InvalidParameters)
end

class RotationTest < Minitest::Test
  def setup
    @sat = "2026-12-05"
    @users = (1..8).to_h { |i| [i.to_s, "user#{i}"] }
    @roster = LibraryRoster.new({}, @users, @sat)
    @roster.change("schedule", "1", true, day: @sat, weeks: "10")
  end

  def test_calendar_excludes_booked_started_and_closed_periods
    roster = LibraryRoster.new({}, @users, @sat, shift_started: ->(key) { key.end_with?("/Morning") })
    assert_equal ["Afternoon"], roster.calendar_periods("1", @sat)
    roster.change("volunteer", "1", false, day: @sat, period: "Afternoon")
    assert_empty roster.calendar_periods("1", @sat)
    assert_equal ["Afternoon"], roster.calendar_periods("2", @sat)
    roster.change("close_day", "1", true, day: "2026-12-06")
    assert_empty roster.calendar_periods("1", "2026-12-06")
    assert_empty roster.calendar_periods("1", "2026-12-07")
  end

  def test_publication_locks_advance_signups_and_preserves_volunteers
    roster = LibraryRoster.new({}, @users, @sat)
    key = "#{@sat}/Morning"
    roster.change("volunteer", "1", false, day: @sat, period: "Morning", advance: "1")
    roster.change("cover", "2", false, shift: key, advance: "1")
    roster.change("withdraw_signup", "1", false, shift: key)
    assert_equal [nil, "2"], roster.sessions.fetch(key)["seats"].map { |seat| seat["user"] }

    roster.change("volunteer", "1", false, day: @sat, period: "Morning", advance: "1")
    assert_includes roster.change("schedule", "1", true, day: @sat, weeks: "1"), key
    assert_equal ["1", "2"], roster.sessions.fetch(key)["seats"].map { |seat| seat["user"] }
    refute roster.sessions.fetch(key)["advance_signup"]
    assert_empty roster.change("schedule", "1", true, day: @sat, weeks: "1")
  end

  def test_regeneration_replaces_only_automatic_assignments_in_range
    roster = LibraryRoster.new({}, @users, @sat)
    key = "#{@sat}/Morning"
    roster.change("volunteer", "1", false, day: @sat, period: "Morning")
    roster.change("schedule", "1", true, day: @sat, weeks: "2")
    seats = roster.sessions.fetch(key)["seats"]
    original_partner = seats.last.fetch("user")
    later = Marshal.load(Marshal.dump(roster.sessions.fetch("2026-12-12/Morning")))
    [original_partner, "1"].each do |id|
      roster.change("weekday_availability", id, false, weekday: "Saturday", value: "0")
    end
    published = roster.change("schedule", "1", true, day: @sat, weeks: "1", regenerate: "1")
    assert_includes published, key
    assert_equal "1", seats.first["user"]
    refute_nil seats.last["user"]
    refute_equal original_partner, seats.last["user"]
    assert_equal later, roster.sessions.fetch("2026-12-12/Morning")
  end

  def test_regeneration_preserves_published_cover_and_legacy_bookings
    key = "#{@sat}/Morning"
    state = { "sessions" => { key => { "seats" => [{ "user" => "1" }, {}] } } }
    roster = LibraryRoster.new(state, @users, @sat)
    roster.change("cover", "2", false, shift: key)
    roster.change("schedule", "1", true, day: @sat, weeks: "1", regenerate: "1")
    assert_equal %w[1 2], roster.sessions.fetch(key)["seats"].map { |seat| seat["user"] }
  end

  def test_review_target_uses_only_upcoming_published_shifts
    roster = LibraryRoster.new({}, @users, @sat)
    roster.change("volunteer", "1", false, day: "2027-01-09", period: "Morning")
    roster.change("close_day", "1", true, day: "2027-01-10")
    assert_nil roster.published_through
    roster.change("schedule", "1", true, day: @sat, weeks: "1")
    assert_equal "2026-12-06", roster.published_through
    roster.change("schedule", "1", true, day: "2027-01-09", weeks: "1")
    assert_equal "2027-01-09", roster.published_through
  end

  def test_weekend_block_and_balanced_pairs
    assert_equal 40, @roster.sessions.size
    assert_equal 10, @roster.notes.size
    assert @roster.sessions.key?("2027-02-07/Afternoon")
    ids = @roster.sessions.values.flat_map do |s|
      pair = s["seats"].map { |seat| seat["user"] }
      assert_equal 2, pair.uniq.size
      pair
    end
    assert_equal [10], ids.group_by(&:itself).values.map(&:length).uniq
    @roster.change("schedule", "1", true, day: @sat, weeks: "10")
    assert_equal 40, @roster.sessions.size
  end

  def test_day_block_closure_and_cover
    @roster.change("block", "1", false, day: @sat)
    saturday = @roster.sessions.select { |key, _| key.start_with?(@sat) }
    refute saturday.values.any? { |s| s["seats"].any? { |seat| seat["user"] == "1" } }
    @roster.change("close_day", "1", true, day: @sat)
    assert saturday.values.all? { |s| s["closed"] && s["seats"].all? { |seat| seat["user"].nil? } }
    @roster.change("reopen_day", "1", true, day: @sat)
    key = "#{@sat}/Morning"
    assert @roster.sessions[key]["seats"].all? { |s| !s["user"] }
    @roster.change("schedule", "1", true, day: @sat, weeks: "10")
    assert @roster.sessions[key]["seats"].all? { |s| !s["user"] }
    ["2", "3"].each { |id| @roster.change("cover", id, false, shift: key) }
    assert_equal %w[2 3], @roster.sessions[key]["seats"].map { |seat| seat["user"] }.sort
    b = "3"
    @roster.change("pause", b, false, first: @sat, last: "2027-03-01")
    refute @roster.sessions.values.any? { |s| s["seats"].any? { |seat| seat["user"] == b } }
  end

  def test_preferences_break_equal_load_ties
    roster = LibraryRoster.new({}, @users, @sat)
    roster.change("preference", "8", false, field: "preferred_day", value: "Saturday")
    roster.change("preference", "8", false, field: "preferred_period", value: "Morning")
    roster.change("schedule", "1", true, day: @sat, weeks: "1")
    assert_equal "8", roster.sessions["#{@sat}/Morning"]["seats"].first["user"]
  end

  def test_preferences_and_date_review_save_independently
    original = Marshal.load(Marshal.dump(@roster.sessions))
    @roster.change("preference", "1", false, field: "preferred_period", value: "Morning")
    assert_nil @roster.preference("1")["through"]
    @roster.change("review_dates", "1", false, through: "2027-03-01")
    @roster.change("preference", "1", false, field: "preferred_day", value: "Saturday")
    @roster.change("preference", "1", false, field: "preferred_day", value: "")
    assert_equal "", @roster.preference("1")["preferred_day"]
    assert_equal "Morning", @roster.preference("1")["preferred_period"]
    assert_equal "2027-03-01", @roster.preference("1")["through"]
    assert_equal original, @roster.sessions
  end

  def test_admin_day_changes_apply_only_to_new_shifts
    original = Marshal.load(Marshal.dump(@roster.sessions))
    @roster.change_days(["Wednesday"], admin: true)
    assert_equal original, @roster.sessions
    @roster.change("schedule", "1", true, day: @sat, weeks: "1")
    assert_equal original.keys.sort, (@roster.sessions.keys & original.keys).sort
    assert_equal ["2026-12-09/Afternoon", "2026-12-09/Morning"], (@roster.sessions.keys - original.keys).sort
    assert_equal original, @roster.sessions.select { |key, _| original.key?(key) }
    assert_equal [@sat, "2026-12-06", "2026-12-09"], @roster.dates_for_week(@sat)
  end

  def test_new_roster_weekdays_require_opt_in
    state = {}
    roster = LibraryRoster.new(state, @users, @sat)
    roster.change_days(%w[Friday Saturday Sunday], admin: true)
    roster = LibraryRoster.new(state, @users, @sat)
    friday = "2026-12-11"
    key = "#{friday}/Morning"

    assert roster.weekday_available?("1", "Saturday")
    refute roster.eligible?("1", key)
    roster.change("schedule", "1", true, day: friday, weeks: 1)
    assert_empty roster.sessions.fetch(key)["seats"].filter_map { |seat| seat["user"] }

    roster.change("weekday_availability", "1", false, weekday: "Friday", value: "1")
    roster.change("cover", "1", false, shift: key)
    assert_equal ["1"], roster.sessions.fetch(key)["seats"].filter_map { |seat| seat["user"] }
    roster.change("schedule", "1", true, day: "2026-12-18", weeks: 1)
    assert_equal ["1"], roster.sessions.fetch("2026-12-18/Morning")["seats"].filter_map { |seat| seat["user"] }
    refute roster.eligible?("2", key)
  end

  def test_weekday_opt_out_keeps_existing_bookings_and_blocks_new_swaps
    offered = "#{@sat}/Morning"
    wanted = "2026-12-06/Morning"
    assert @roster.swap_possible?("1", offered, "5", wanted)

    @roster.change("weekday_availability", "1", false, weekday: "Sunday", value: "0")
    assert_raises(Discourse::InvalidParameters) do
      @roster.change("weekday_availability", "1", false, weekday: "Saturday", value: "0")
    end
    @roster.change("notification_preferences", "1", false, shift_reminders: "1")

    refute @roster.swap_possible?("1", offered, "5", wanted)
    assert_includes @roster.sessions.fetch(offered)["seats"].filter_map { |seat| seat["user"] }, "1"
    assert_includes @roster.reminder_recipients(offered), "1"
    refute @roster.eligible?("1", "2026-12-20/Morning")
  end

  def test_manual_schedule_and_unschedule
    roster = LibraryRoster.new({}, @users, @sat)
    day = "2026-12-19"
    key = "#{day}/Morning"
    roster.change("manual_schedule", "1", true, day: day, period: "Morning", user: "3")
    assert_equal ["3", nil], roster.sessions.fetch(key)["seats"].map { |seat| seat["user"] }

    roster.change("manual_schedule", "1", true, day: day, period: "Morning", user: "4")
    assert_equal ["3", "4"], roster.sessions.fetch(key)["seats"].map { |seat| seat["user"] }

    assert_raises(Discourse::InvalidParameters) do
      roster.change("manual_schedule", "1", true, day: day, period: "Morning", user: "5")
    end

    roster.change("assign_seat", "1", true, shift: key, seat: "0", user: "")
    assert_equal [nil, "4"], roster.sessions.fetch(key)["seats"].map { |seat| seat["user"] }
  end

  def test_one_off_signup_is_preserved_without_making_other_sundays_available
    roster = LibraryRoster.new({}, @users, @sat)
    day = "2026-12-13"
    key = "#{day}/Morning"
    roster.change("weekday_availability", "1", false, weekday: "Sunday", value: "0")
    roster.change("volunteer", "1", false, day: day, period: "Morning")
    roster.change("schedule", "2", true, day: day, weeks: "2")

    assert_equal "1", roster.sessions.fetch(key)["seats"].first["user"]
    assert_equal [key], roster.sessions.keys.select { |k| k.start_with?(day, "2026-12-20") && roster.sessions[k]["seats"].any? { |seat| seat["user"] == "1" } }
    refute roster.weekday_available?("1", "Sunday")
    roster.change("block", "1", false, day: "2026-12-20", period: "Morning")
    refute roster.available_to_volunteer?("1", "2026-12-20/Morning")
  end

  def test_existing_roster_weekdays_start_available
    roster = LibraryRoster.new({ "roster_days" => %w[Friday Saturday] }, @users, @sat)
    assert roster.weekday_available?("1", "Friday")
    refute roster.weekday_available?("1", "Sunday")
  end

  def test_generation_preserves_elapsed_and_all_day_slots
    later_day = "2026-12-06"
    state = { "sessions" => { later_day => { "user" => "1", "post" => 9 } } }
    roster = LibraryRoster.new(state, @users, @sat, shift_started: ->(key) { key == "#{@sat}/Morning" })

    roster.change("schedule", "1", true, day: @sat, weeks: 1)

    assert_equal ["#{@sat}/Afternoon", later_day], roster.sessions.keys.sort
    assert_equal [@sat], roster.dates_for_week(@sat)
    assert_equal({ "seats" => [{ "user" => "1" }], "post" => 9 }, roster.sessions.fetch(later_day))
  end

  def test_time_away_preserves_started_bookings
    morning = "#{@sat}/Morning"
    afternoon = "#{@sat}/Afternoon"
    state = { "sessions" => {
      morning => { "seats" => [{ "user" => "1" }, {}] },
      afternoon => { "seats" => [{ "user" => "1" }, {}] },
    } }
    roster = LibraryRoster.new(state, @users, @sat, shift_started: ->(key) { key == morning })

    roster.change("pause", "1", false, first: @sat, last: @sat)

    assert_equal "1", roster.sessions.fetch(morning)["seats"].first["user"]
    assert_nil roster.sessions.fetch(afternoon)["seats"].first["user"]
    assert_equal({ rostered: 1, upcoming: 0, first_day: @sat, rate: 50.0 }, roster.workload.fetch("1"))
  end

  def test_closures_preserve_started_bookings
    morning = "#{@sat}/Morning"
    state = { "sessions" => { morning => { "seats" => [{ "user" => "1" }, {}] } } }
    roster = LibraryRoster.new(state, @users, @sat, shift_started: ->(key) { key == morning })

    roster.change("close_day", "1", true, day: @sat)

    assert_equal({ "seats" => [{ "user" => "1" }, {}] }, roster.sessions.fetch(morning))
    assert roster.sessions.fetch("#{@sat}/Afternoon")["closed"]
    assert_equal [morning, "#{@sat}/Afternoon"], roster.sessions.keys
  end

  def test_trade_requires_both_shifts_to_be_in_the_future
    morning = "#{@sat}/Morning"
    afternoon = "#{@sat}/Afternoon"
    state = { "sessions" => {
      morning => { "seats" => [{ "user" => "1" }, {}] },
      afternoon => { "seats" => [{ "user" => "2" }, {}] },
    } }
    roster = LibraryRoster.new(state, @users, @sat)
    roster.change("offer_swap", "2", false, offered: afternoon, auto_accept: "0")
    offer = roster.offers.keys.first
    roster.change("claim_offer", "1", false, id: offer, wanted: morning)
    assert_equal 1, roster.swaps.size

    after_start = LibraryRoster.new(state, @users, @sat, shift_started: ->(key) { key == morning })

    refute after_start.swap_possible?("1", morning, "2", afternoon)
    refute after_start.swap_possible?("2", afternoon, "1", morning)
    assert_empty after_start.swaps
    assert_equal "1", after_start.sessions.fetch(morning)["seats"].first["user"]
    assert_equal "2", after_start.sessions.fetch(afternoon)["seats"].first["user"]
  end

  def test_open_offer_checks_both_incoming_shifts_and_preserves_partners
    offered = "#{@sat}/Morning"
    wanted = "2026-12-06/Morning"
    before = Marshal.load(Marshal.dump(@roster.sessions))
    2.times { @roster.change("offer_swap", "1", false, offered: offered) }
    assert_equal before, @roster.sessions
    assert_equal 1, @roster.offers.size
    id = @roster.offers.keys.first
    [["1", "2026-12-06", nil], ["5", @sat, "Morning"]].each do |user, day, period|
      @roster.change("block", user, false, day: day, period: period)
      refute @roster.swap_possible?("1", offered, "5", wanted)
      @roster.change("unblock", user, false, day: day, period: period)
    end
    @roster.change("claim_offer", "5", false, id: id, wanted: wanted)
    assert_equal %w[5 2], @roster.sessions[offered]["seats"].map { |seat| seat["user"] }
    assert_equal %w[1 6], @roster.sessions[wanted]["seats"].map { |seat| seat["user"] }
    assert_empty @roster.offers
  end

  def test_open_offer_can_require_approval
    offered = "#{@sat}/Morning"
    wanted = "2026-12-06/Morning"
    before = Marshal.load(Marshal.dump(@roster.sessions))

    @roster.change("offer_swap", "1", false, offered: offered, auto_accept: "0")
    id = @roster.offers.keys.first
    2.times { @roster.change("claim_offer", "5", false, id: id, wanted: wanted) }

    assert_equal before, @roster.sessions
    assert_equal 1, @roster.swaps.size

    @roster.change("accept_swap", "1", false, id: @roster.swaps.keys.first)

    assert_equal %w[5 2], @roster.sessions[offered]["seats"].map { |seat| seat["user"] }
    assert_equal %w[1 6], @roster.sessions[wanted]["seats"].map { |seat| seat["user"] }
    assert_empty @roster.offers
    assert_empty @roster.swaps
  end

  def test_blocking_destination_invalidates_swap
    @roster.change("offer_swap", "1", false, offered: "#{@sat}/Morning", auto_accept: "0")
    @roster.change("claim_offer", "5", false, id: @roster.offers.keys.first, wanted: "2026-12-06/Morning")
    assert_equal 1, @roster.swaps.size
    @roster.change("block", "1", false, day: "2026-12-06")
    assert_empty @roster.swaps
    assert_equal "1", @roster.sessions["#{@sat}/Morning"]["seats"].first["user"]
  end

  def test_partial_block_and_partial_unblock_of_a_whole_day
    roster = LibraryRoster.new({}, { "1" => "One", "2" => "Two" }, @sat)
    roster.change("schedule", "1", true, day: @sat, weeks: "1")
    roster.change("block", "1", false, day: @sat, period: "Morning")
    assert_nil roster.sessions["#{@sat}/Morning"]["seats"].first["user"]
    assert_equal "1", roster.sessions["#{@sat}/Afternoon"]["seats"].first["user"]
    assert roster.blocked?("1", "#{@sat}/Morning")
    refute roster.blocked?("1", "#{@sat}/Afternoon")
    roster.change("block", "1", false, day: @sat)
    roster.change("unblock", "1", false, day: @sat, period: "Morning")
    refute roster.blocked?("1", "#{@sat}/Morning")
    assert roster.blocked?("1", "#{@sat}/Afternoon")
    roster.change("cover", "1", false, shift: "#{@sat}/Morning")
    assert_equal "1", roster.sessions["#{@sat}/Morning"]["seats"].first["user"]
  end

  def test_advance_closure_survives_generation_and_reopening_needs_cover
    state = {}
    roster = LibraryRoster.new(state, @users, @sat)
    closed = "2027-02-06"
    roster.change("close_day", "1", true, day: closed)
    roster = LibraryRoster.new(state, @users, @sat)
    roster.change("schedule", "1", true, day: closed, weeks: "1")
    morning = roster.sessions.fetch("#{closed}/Morning")
    afternoon = roster.sessions.fetch("#{closed}/Afternoon")
    assert [morning, afternoon].all? { |s| s["closed"] && s["seats"].all? { |seat| !seat["user"] } }
    assert roster.sessions.fetch("2027-02-07/Morning")["seats"].all? { |seat| seat["user"] }
    roster.change("reopen_day", "1", true, day: closed)
    roster.change("schedule", "1", true, day: closed, weeks: "1")
    assert [morning, afternoon].all? { |s| !s["closed"] && s["seats"].all? { |seat| !seat["user"] } }
  end

  def test_workload_includes_all_librarians_and_past_assignments
    state = { "sessions" => {
      "2026-11-01" => { "user" => "1", "done" => true },
      "2026-11-08" => { "user" => "1" },
      @sat => { "seats" => [{ "user" => "1" }, { "user" => "2", "done" => true }] },
      "2026-12-06/Morning" => { "closed" => true, "seats" => [{}, {}] }
    } }
    roster = LibraryRoster.new(state, @users, @sat)
    roster.change("pause", "3", false, first: @sat, last: @sat)
    assert_equal @users.keys.sort, roster.workload.keys.sort
    assert_equal({ rostered: 3, upcoming: 1, first_day: "2026-11-01", rate: 100.0 }, roster.workload.fetch("1"))
    assert_equal({ rostered: 1, upcoming: 1, first_day: @sat, rate: 100.0 }, roster.workload.fetch("2"))
    assert_equal({ rostered: 0, upcoming: 0, first_day: nil, rate: 0.0 }, roster.workload.fetch("3"))
  end

  def test_absence_is_inclusive_and_does_not_refill_released_seats
    users = { "1" => "One", "2" => "Two" }
    roster = LibraryRoster.new({}, users, @sat)
    roster.change("schedule", "1", true, day: @sat, weeks: "2")
    roster.change("pause", "1", false, first: "2026-12-06", last: "2026-12-12")
    ["2026-12-06", "2026-12-12"].each do |day|
      assert roster.paused?("1", day)
      assert_nil roster.sessions["#{day}/Morning"]["seats"].first["user"]
    end
    [@sat, "2026-12-13"].each do |day|
      refute roster.paused?("1", day)
      assert_equal "1", roster.sessions["#{day}/Morning"]["seats"].first["user"]
    end
    roster.change("remove_pause", "1", false, first: "2026-12-06", last: "2026-12-12")
    refute roster.paused?("1", "2026-12-06")
    assert_nil roster.sessions["2026-12-06/Morning"]["seats"].first["user"]
  end

  def test_legacy_session_retains_assignment_and_calendar_post
    state = { "sessions" => { @sat => { "done" => true, "user" => "1", "post" => 9 } } }
    roster = LibraryRoster.new(state, @users, @sat)
    assert_equal "1", roster.sessions[@sat]["seats"].first["user"]
    assert_equal 9, roster.sessions[@sat]["post"]
  end
end
