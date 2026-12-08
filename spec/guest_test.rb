# frozen_string_literal: true

require "minitest/autorun"
require "date"
require_relative "../lib/library_roster"
require_relative "../lib/library_roster_import"

class GuestTest < Minitest::Test
  def test_guest_link_preserves_both_identities_when_a_booking_conflicts
    day = "2027-01-09"
    key = "#{day}/Morning"
    state = {
      "guests" => { "guest-1" => "River" },
      "sessions" => { key => { "seats" => [{ "user" => "guest-1" }, {}] } },
      "preferences" => { "1" => { "away" => [day] } },
    }
    roster = LibraryRoster.new(state, { "1" => "Chris" }, day)

    error = assert_raises(LibraryRoster::GuestLinkConflict) do
      roster.change("link_guest", "99", true, guest: "guest-1", account: "1")
    end

    assert_includes error.message, "2027-01-09"
    assert_equal "River", roster.guests.fetch("guest-1")
    assert_equal "guest-1", roster.sessions.fetch(key)["seats"].first["user"]
  end

  def test_guest_availability_history_and_link_to_a_group_member
    state = {}
    accounts = { "1" => "Chris", "2" => "Alice" }
    day = "2027-01-09"
    roster = LibraryRoster.new(state, accounts, day)
    roster.change("add_guest", "99", true, name: "  River Jones ")
    guest = roster.guests.key("River Jones")
    refute_nil guest
    refute accounts.key?(guest)

    roster.change("guest_block", "99", true, guest: guest, day: day, period: "Morning")
    roster.change("block", "1", false, day: day, period: "Morning")
    roster.change("partner_preference", "2", false, partner_mode: "only", partner_id: guest)
    roster.change("schedule", "99", true, day: day, weeks: 2)
    assert_operator roster.workload.fetch(guest)[:upcoming], :>, 0
    refute roster.sessions.fetch("#{day}/Morning")["seats"].any? { |s| s["user"] == guest }

    # The two identities can already share a historical shift before linking.
    past = "2027-01-02"
    csv = "date,shift,username,status\n#{past},morning,Chris,rostered\n#{past},morning,River Jones,worked"
    imported = LibraryRosterImport.new(csv, roster, roster.members, day)
    assert_empty imported.errors
    imported.apply!

    roster = LibraryRoster.new(state, accounts, day)
    shifts_before = roster.sessions.transform_values { |shift| shift["seats"].filter_map { |s| s["user"] } }
    roster.change("link_guest", "99", true, guest: guest, account: "1")
    assert_empty roster.guests
    refute roster.members.key?(guest)
    assert_equal "1", roster.preference("2")["partner_id"]
    assert roster.blocked?("1", "#{day}/Morning")
    assert_equal 1, roster.sessions.fetch("#{past}/Morning")["seats"].count { |seat| seat["user"] == "1" }
    roster.sessions.each do |key, shift|
      expected = shifts_before.fetch(key).map { |id| id == guest ? "1" : id }.uniq.sort
      assert_equal expected, shift["seats"].filter_map { |s| s["user"] }.sort
    end
    assert_empty LibraryRoster.new(state, accounts, day).guests
  end

  def test_guest_preferences_window_and_transfer_on_link
    state = {}
    accounts = { "1" => "Alice" }
    roster = LibraryRoster.new(state, accounts, "2026-12-01")
    roster.change("add_guest", "1", true, name: "River")
    guest = roster.guests.keys.first

    roster.change("guest_preferences", "1", true,
                  guest: guest, guest_from: "2026-12-10", guest_through: "2026-12-20",
                  day: "Sunday", period: "Afternoon", weekend: "1")

    assert roster.paused?(guest, "2026-12-09")
    refute roster.paused?(guest, "2026-12-12")
    assert roster.paused?(guest, "2026-12-21")

    roster.change("link_guest", "1", true, guest: guest, account: "1")
    pref = roster.preference("1")
    assert_equal "Sunday", pref["preferred_day"]
    assert_equal "Afternoon", pref["preferred_period"]
    assert_equal "1", pref["max_shifts_per_week"]
    assert_nil pref["guest_from"]
    assert_nil pref["guest_through"]
  end
end
