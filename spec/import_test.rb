# frozen_string_literal: true

require "minitest/autorun"
require_relative "../lib/library_roster"
require_relative "../lib/library_roster_import"

class ImportTest < Minitest::Test
  def setup
    @users = { "1" => "Elizabeth", "2" => "Bingley", "3" => "Lydia" }
    @today = "2027-01-09"
    @roster = LibraryRoster.new({}, @users, @today)
  end

  def preview(csv)
    LibraryRosterImport.new(csv, @roster, @users, @today)
  end

  def test_preview_repeat_with_legacy_status
    csv = "date,shift,username\n2026-11-07,Morning,elizabeth"
    first = preview(csv)
    assert_empty first.errors
    assert_empty @roster.sessions
    first.apply!
    assert_equal 1, preview(csv).skipped
    legacy = preview("date,shift,username,status\n2026-11-07,Morning,elizabeth,worked")
    assert_equal 1, legacy.skipped
    legacy.apply!
    refute @roster.sessions.fetch("2026-11-07/Morning")["seats"].first.key?("done")
    assert_equal({ rostered: 1, upcoming: 0, first_day: "2026-11-07", rate: 100.0 }, @roster.workload.fetch("1"))
  end

  def test_conflict_is_atomic_and_names_must_resolve
    csv = "date,shift,username\n" + %w[Elizabeth Bingley Lydia Unknown].map { |n| "2026-11-07,Morning,#{n}" }.join("\n")
    result = preview(csv)
    assert_equal 2, result.errors.size
    assert_raises(LibraryRosterImport::Invalid) { result.apply! }
    assert_empty @roster.sessions
  end

  def test_sheet_preserves_assignments_and_empty_places
    csv = "Weekend Shift Roster\nSaturday,Sunday,Sat Morning,,Sat Afternoon,,Sun Morning,,Sun Afternoon,\n,,Person 1,Person 2,Person 1,Person 2,Person 1,Person 2,Person 1,Person 2\nSat 7 Nov 26,Sun 8 Nov 26,Elizabeth,Bingley,Lydia,,LIBRARY CLOSED,LIBRARY CLOSED,,"
    result = preview(csv)
    assert_empty result.errors
    assert_equal 3, result.added
    result.apply!
    assert_nil @roster.sessions.fetch("2026-11-07/Afternoon")["seats"].last["user"]
    assert_equal 3, preview(csv).skipped
  end

  def test_future_dates_import_cleanly
    import = preview("date,shift,username\n2027-01-09,Morning,Elizabeth")
    assert_empty import.errors
    assert_equal 1, import.added
  end
end
