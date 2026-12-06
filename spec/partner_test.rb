# frozen_string_literal: true

require "minitest/autorun"
require "date"
require_relative "../lib/library_roster"

class PartnerTest < Minitest::Test
  def setup
    @day = "2027-01-09"
    @members = { "1" => "Elizabeth", "2" => "Bingley", "3" => "Bennet", "4" => "Collins" }
    @roster = LibraryRoster.new({}, @members, @day)
  end

  def pair(id, mode, partner = nil)
    @roster.change("partner_preference", id, false, partner_mode: mode, partner_id: partner)
  end

  def schedule
    @roster.change("schedule", "1", true, day: @day, weeks: 1)
    @roster.sessions.transform_values { |s| s["seats"].filter_map { |seat| seat["user"] } }
  end

  def test_preferred_partner_breaks_ties_and_can_work_apart
    pair("1", "prefer", "4")
    assert_includes schedule.values, %w[1 4]

    @roster = LibraryRoster.new({}, @members.slice("1", "2", "4"), @day)
    pair("1", "prefer", "4")
    @roster.change("block", "4", false, day: @day)
    assert_equal %w[1 2], schedule.fetch("#{@day}/Morning")
  end

  def test_required_partner_is_one_way_and_survives_reload_and_membership_changes
    state = {}
    @roster = LibraryRoster.new(state, @members, @day)
    pair("1", "only", "4")
    @roster.change("block", "4", false, day: @day, period: "Morning")
    @roster.change("block", "1", false, day: @day, period: "Afternoon")
    @roster = LibraryRoster.new(state, @members, @day)
    shifts = schedule
    refute_includes shifts.fetch("#{@day}/Morning"), "1"
    assert_includes shifts.fetch("#{@day}/Afternoon"), "4"
    assert_includes shifts.values, %w[1 4]
    published = Marshal.load(Marshal.dump(@roster.sessions))
    @roster = LibraryRoster.new(state, @members.reject { |id, _| id == "4" }, @day)
    @roster.change("schedule", "2", true, day: "2027-01-16", weeks: 1)
    assert @roster.sessions.reject { |key, _| published.key?(key) }.values.none? { |s| s["seats"].any? { |seat| seat["user"] == "1" } }
    pair("1", "none")
    assert_nil @roster.preference("1")["partner_id"]
    assert_equal published, @roster.sessions.slice(*published.keys)
  end

  def test_swap_cannot_separate_required_partners
    shifts = schedule
    offered, wanted = shifts.keys.first(2)
    owner, remaining = shifts.fetch(offered)
    incoming = shifts.fetch(wanted).first
    assert @roster.swap_possible?(owner, offered, incoming, wanted)
    pair(remaining, "only", owner)
    refute @roster.swap_possible?(owner, offered, incoming, wanted)
    refute @roster.compatible_pair?([remaining, incoming])
    assert_equal shifts, schedule
  end

  def test_soft_requests_preserve_the_batch_workload_balance
    seed = Integer(ENV.fetch("ROSTER_SEED", "72"))
    random = Random.new(seed)
    25.times do |trial|
      start = @day
      blocked = @members.keys.to_h do |id|
        [id, (0..8).filter_map { |n| (Date.iso8601(start) + n).iso8601 if random.rand < 0.3 }]
      end
      scores = [false, true].map do |prefer|
        roster = LibraryRoster.new({}, @members, start)
        blocked.each do |id, dates|
          dates.each do |date|
            next if !%w[Saturday Sunday].include?(Date.iso8601(date).strftime("%A"))
            roster.change("block", id, false, day: date)
          end
        end
        roster.change("partner_preference", "1", false, partner_mode: "prefer", partner_id: "4") if prefer
        roster.change("schedule", "1", true, day: start, weeks: 2)
        weekly = Hash.new(0)
        roster.sessions.each do |key, shift|
          week = roster.week_start(Date.iso8601(key.split("/").first))
          shift["seats"].each { |s| weekly[[s["user"], week]] += 1 if s["user"] }
        end
        counts = roster.workload.values.map { |row| row[:upcoming] }
        [counts.sum, counts.sum { |n| n * n }, weekly.values.sum { |n| n * n }]
      end
      assert_equal scores.first, scores.last, "ROSTER_SEED=#{seed}, trial=#{trial}"
    end
  end

  def test_generated_pairs_maximise_shift_coverage_under_mixed_partner_rules
    seed = Integer(ENV.fetch("ROSTER_SEED", "31"))
    random = Random.new(seed)
    40.times do |trial|
      context = "ROSTER_SEED=#{seed}, trial=#{trial}"
      @roster = LibraryRoster.new({}, @members, @day)
      rules = @members.keys.to_h do |id|
        mode = %w[none prefer only].sample(random: random)
        other = (@members.keys - [id]).sample(random: random)
        pair(id, mode, other)
        [id, [mode, other]]
      end
      blocked = @members.keys.sample(random.rand(5), random: random)
      blocked.each { |id| @roster.change("block", id, false, day: @day, period: "Morning") }
      # A closure and a published vacancy are both deliberate instructions.
      closed = "2027-01-16"
      @roster.change("close_day", "1", true, day: closed)
      vacancy = "#{@day}/Afternoon"
      @roster.sessions[vacancy] = { "seats" => [{}, {}], "post" => 123 }
      existing = Marshal.load(Marshal.dump(@roster.sessions))
      @roster.change("schedule", "1", true, day: @day, weeks: 2)
      assert_equal existing, @roster.sessions.slice(*existing.keys), context
      generated = @roster.sessions.reject { |key, _| existing.key?(key) }
      expected = %w[2027-01-09 2027-01-10 2027-01-17].product(%w[Morning Afternoon]).map { |parts| parts.join("/") } - [vacancy]
      assert_equal expected.sort, generated.keys.sort, context
      generated.each do |key, shift|
        assigned = shift["seats"].filter_map { |seat| seat["user"] }
        available = key == "#{@day}/Morning" ? @members.keys - blocked : @members.keys
        choices = (0..2).flat_map { |n| available.combination(n).to_a }.select do |team|
          team.all? { |id| rules[id][0] != "only" || team.include?(rules[id][1]) }
        end
        assert_includes choices, assigned.sort, context
        assert_equal choices.map(&:size).max, assigned.size, context
      end
      published = Marshal.load(Marshal.dump(@roster.sessions))
      @roster.change("schedule", "1", true, day: @day, weeks: 2)
      assert_equal published, @roster.sessions, context
    end
  end
end
