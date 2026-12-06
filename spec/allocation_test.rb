# frozen_string_literal: true

require "minitest/autorun"
require "date"
require_relative "../lib/library_roster"

class AllocationTest < Minitest::Test
  def test_volunteering_for_cover_counts_towards_the_next_allocation
    seed = Integer(ENV.fetch("ROSTER_SEED", "42"))
    random = Random.new(seed)
    users = (1..16).to_h { |id| [id.to_s, "user#{id}"] }
    24.times do |trial|
      actor, partner = users.keys.sample(2, random: random)
      weeks = random.rand(2..4)
      # With spare capacity, past cover still reduces future assignments.
      covers = [0, 4].map do |count|
        state = {}
        %w[2026-12-26 2026-12-27 2027-01-02 2027-01-03].each_with_index do |date, offset|
          key = "#{date}/Morning"
          roster = LibraryRoster.new(state, users, date)
          roster.sessions[key] = { "seats" => [{}, {}] }
          if offset < count
            roster.change("cover", actor, false, shift: key)
          end
        end
        roster = LibraryRoster.new(state, users, "2027-01-09")
        if trial.odd?
          roster.change("partner_preference", actor, false, partner_mode: "prefer", partner_id: partner)
        end
        roster.change("schedule", actor, true, day: "2027-01-09", weeks: weeks)
        roster.workload.fetch(actor).fetch(:upcoming)
      end
      assert_operator covers.first, :>, covers.last, "ROSTER_SEED=#{seed}, trial=#{trial}"
    end
  end

  def test_spreads_weekend_shifts_even_with_uneven_history
    saturday = "2027-01-09"
    [4, 8].each do |count|
      users = (1..count).to_h { |n| [n.to_s, n.to_s] }
      roster = LibraryRoster.new({}, users, saturday)
      4.times do |i|
        roster.sessions["2026-12-0#{i + 1}/Morning"] = { "seats" => [{ "user" => "1" }] }
      end
      roster.change("volunteer", "1", false, day: saturday, period: "Morning")
      roster.change("schedule", "1", true, day: saturday, weeks: 1)
      weekend = roster.sessions.select { |key, _| key.start_with?("2027-01") }
      booked = weekend.values.flat_map { |shift| shift["seats"].map { |seat| seat.fetch("user") } }
      assert_equal 8, booked.size
      assert_equal users.keys.sort, booked.uniq.sort
      weekend.keys.group_by { |key| key.split("/").first }.each_value do |keys|
        ids = keys.flat_map { |key| weekend.fetch(key)["seats"].map { |seat| seat.fetch("user") } }
        assert_equal ids.uniq, ids
      end
      assert_equal "1", weekend.fetch("#{saturday}/Morning")["seats"].first["user"]
    end
  end

  def test_generated_rosters_match_exhaustive_optimum
    days = %w[2027-01-09 2027-01-16]
    keys = days.product(LibraryRoster::PERIODS).map { |pair| pair.join("/") }
    seed = Integer(ENV.fetch("ROSTER_SEED", "42"))
    random = Random.new(seed)
    80.times do |trial|
      context = "ROSTER_SEED=#{seed}, trial=#{trial}"
      users = (1..(trial % 5)).to_h { |n| [n.to_s, n.to_s] }
      prefs = users.keys.to_h do |id|
        [id, { "away" => (keys + days).select { random.rand < 0.15 },
               "pauses" => random.rand < 0.25 ? [[days.first, days.first]] : [],
               "preferred_day" => [nil, "Saturday", "Sunday"].sample(random: random),
               "preferred_period" => [nil, *LibraryRoster::PERIODS].sample(random: random),
               "max_shifts_per_week" => [nil, "1", "2"].sample(random: random) }]
      end
      past = users.keys.sample(2, random: random)
      booked = users.keys.sample(2, random: random)
      history = {
        "2026-12-05/Morning" => { "seats" => past.map { |id| { "user" => id } } },
        "2027-01-10/Morning" => { "seats" => booked.map { |id| { "user" => id } } }
      }
      published = Marshal.load(Marshal.dump(history))
      roster = LibraryRoster.new({ "sessions" => history, "preferences" => prefs, "roster_days" => ["Saturday"] }, users, days.first)
      roster.change("schedule", "1", true, day: days.first, weeks: "2")
      actual = keys.map { |k| roster.sessions.fetch(k)["seats"].filter_map { |s| s["user"] } }
      choices = keys.map do |k|
        day = k.split("/").first
        available = users.keys.reject do |id|
          pref = prefs.fetch(id)
          pref["away"].include?(k) || pref["away"].include?(day) ||
            pref["pauses"].any? { |first, last| day.between?(first, last) }
        end
        available.combination([2, available.size].min).to_a
      end
      actual.each_with_index { |pair, i| assert_includes choices[i], pair.sort, context }
      score = lambda do |pairs|
        workers = pairs.flatten + past + booked
        workload = workers.tally.values.sum { |n| n * n }
        weekly = pairs.each_slice(2).with_index.sum do |week, index|
          base = (index.zero? ? booked : []).tally
          counts = (week.flatten + (index.zero? ? booked : [])).tally
          counts.sum do |id, total|
            limit = Integer(prefs[id]["max_shifts_per_week"].to_s, exception: false)
            (base.fetch(id, 0)...total).sum { |k| (limit && k >= limit) ? k * 2 : k }
          end
        end
        week0 = (pairs[0, 2].flatten + booked).uniq
        week1 = pairs[2, 2].flatten.uniq
        consecutive = (week0 & week1).size
        preference = pairs.zip(keys).sum do |ids, key|
          ids.sum do |id|
            preferred = prefs[id]["preferred_period"]
            day_penalty = { nil => 1, "Saturday" => 0, "Sunday" => 2 }.fetch(prefs[id]["preferred_day"])
            day_penalty + (preferred.nil? ? 1 : (key.end_with?(preferred) ? 0 : 2))
          end
        end
        day_repeats = pairs.each_slice(2).sum { |slots| slots.flatten.size - slots.flatten.uniq.size }
        weekend_repeats = pairs.flatten.size + booked.size - week0.size - week1.size
        [day_repeats, weekend_repeats, workload, weekly, consecutive, preference]
      end
      optimum = choices.first.product(*choices.drop(1)).map(&score).min
      assert_equal optimum, score.call(actual), context
      assert_equal published, roster.sessions.slice(*published.keys), context
      snapshot = Marshal.load(Marshal.dump(roster.sessions))
      roster.change("schedule", "1", true, day: days.first, weeks: "2")
      assert_equal snapshot, roster.sessions, context
    end
  end
end
