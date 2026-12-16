# frozen_string_literal: true

require "minitest/autorun"
require "date"
require_relative "../lib/library_roster"

class NotificationTest < Minitest::Test
  def setup
    @day = "2027-01-09"
    @offered = "#{@day}/Morning"
    @wanted = "2027-01-10/Afternoon"
    @members = %w[a b c d e].to_h { |id| [id, id] }
    @roster = LibraryRoster.new({}, @members, @day)
    @roster.sessions[@offered] = shift("a", "b")
    @roster.sessions[@wanted] = shift("c", "d")
    @offer = { "from" => "a", "offered" => @offered }
  end

  def shift(*ids)
    { "seats" => ids.map { |id| { "user" => id } } }
  end

  def opt(id, reminders: false, swaps: false)
    @roster.change("notification_preferences", id, false,
                   shift_reminders: reminders ? "1" : nil, swap_alerts: swaps ? "1" : nil)
  end

  def recipients
    @roster.swap_alert_recipients(@offer, @roster.sessions.keys)
  end

  def test_independent_opt_ins_only_alert_claimants_and_only_once_per_offer
    assert_empty recipients
    opt("a", swaps: true)
    opt("b", swaps: true)
    opt("c", reminders: true)
    opt("d", swaps: true)
    opt("e", swaps: true)
    @roster.sessions["2027-01-16/Morning"] = shift("c", "d")
    assert_equal ["d", "e"], recipients
    assert_equal ["c"], @roster.reminder_recipients(@wanted)
    opt("d")
    assert_equal ["e"], recipients
    opt("e")
    assert_empty recipients
  end

  def test_changing_one_notification_preserves_the_other
    opt("c", reminders: true)
    @roster.change("notification_preferences", "c", false, field: "swap_alerts", value: "1")
    assert_equal [true, true], @roster.preference("c").values_at("shift_reminders", "swap_alerts")

    @roster.change("notification_preferences", "c", false, field: "shift_reminders", value: "0")
    assert_equal [false, true], @roster.preference("c").values_at("shift_reminders", "swap_alerts")
  end

  def test_rechecks_availability_for_both_ends_of_the_trade
    opt("c", swaps: true)
    @roster.change("block", "c", false, day: @day, period: "Afternoon")
    assert_equal ["c"], recipients
    @roster.change("block", "c", false, day: @day, period: "Morning")
    assert_empty recipients
    @roster.change("unblock", "c", false, day: @day)
    @roster.change("block", "a", false, day: "2027-01-10")
    assert_equal ["c"], recipients
    @roster.change("unblock", "a", false, day: "2027-01-10")
    @roster.change("pause", "c", false, first: @day, last: @day)
    assert_empty recipients
    @roster.change("remove_pause", "c", false, first: @day, last: @day)
    @roster.change("partner_preference", "b", false, partner_mode: "only", partner_id: "a")
    assert_empty recipients
  end

  def test_no_alert_when_offered_shift_started_but_swapless_volunteers_alert_while_their_own_shift_starts
    opt("c", swaps: true)
    assert_empty @roster.swap_alert_recipients(@offer, @roster.sessions.keys - [@offered])
    assert_equal ["c"], @roster.swap_alert_recipients(@offer, @roster.sessions.keys - [@wanted])
  end

  def test_reminders_follow_current_eligible_assignments
    opt("a", reminders: true)
    opt("b", reminders: true)
    opt("c", reminders: true)
    @roster.sessions[@offered]["reminded"] = ["a"]
    assert_equal ["b"], @roster.reminder_recipients(@offered)
    @roster.sessions[@offered]["seats"][1] = { "user" => "c" }
    assert_equal ["c"], @roster.reminder_recipients(@offered)
    @roster.sessions[@offered]["closed"] = true
    assert_empty @roster.reminder_recipients(@offered)
  end
end
