# frozen_string_literal: true

require "securerandom"
require_relative "library_roster_allocator"

class LibraryRoster
  attr_reader :sessions, :preferences, :notes, :days, :swaps, :offers

  def initialize(state, members, today, shift_started: nil)
    @state = state
    @days = state.fetch("roster_days", %w[Saturday Sunday])
    @sessions = state["sessions"] ||= {}
    @preferences = state["preferences"] ||= {}
    @notes = state["weekend_notes"] ||= {}
    @sessions.each_value do |s|
      next if s.key?("seats")
      s["seats"] = [{ "user" => s.delete("user") }]
    end
    @members = members
    @today = today
    @shift_started = shift_started
    @offers = state["offers"] ||= {}
    @swaps = state["swaps"] ||= {}
    discard_invalid_swaps
  end

  def week_start(date)
    date - (date.wday - 6) % 7
  end

  def dates_for_week(start)
    (Date.iso8601(start)..Date.iso8601(start) + 6).map(&:iso8601).select do |day|
      PERIODS.any? { |period| sessions.key?("#{day}/#{period}") }
    end
  end

  def change_days(values, admin:)
    raise Discourse::InvalidAccess unless admin
    chosen = Array(values)
    raise Discourse::InvalidParameters if chosen.empty? || (chosen - Date::DAYNAMES).any?
    @days = @state["roster_days"] = chosen.uniq
  end

  def preference(id)
    preferences.fetch(id, { "away" => [], "out" => false })
  end

  def paused?(id, day)
    pref = preference(id)
    pref["out"] || Array(pref["pauses"]).any? { |first, last| first <= day && day <= last }
  end

  PERIODS = %w[Morning Afternoon].freeze

  def blocked?(id, key)
    day, period = key.split("/")
    away = preference(id)["away"]
    away.include?(day) || (period ? away.include?(key) : PERIODS.any? { |p| away.include?("#{day}/#{p}") })
  end

  def workload
    counts = @members.keys.to_h { |id| [id, { rostered: 0, upcoming: 0 }] }
    sessions.each do |key, shift|
      next if shift["closed"]
      upcoming = upcoming_shift?(key)
      shift["seats"].each do |seat|
        row = counts[seat["user"]]
        next unless row
        row[:rostered] += 1
        row[:upcoming] += 1 if upcoming
      end
    end
    counts
  end

  def upcoming_shift?(key)
    day = key.split("/").first
    day > @today || (day == @today && !@shift_started&.call(key))
  end

  def swap_possible?(from, offered, to, wanted)
    return false if from == to || offered == wanted
    [[from, offered, to], [to, wanted, from]].all? do |owner, key, incoming|
      shift = sessions[key]
      next false unless shift && !shift["closed"]
      day = key.split("/").first
      day >= @today && eligible?(incoming, key) &&
        shift["seats"].any? { |seat| seat["user"] == owner } &&
        shift["seats"].none? { |seat| seat["user"] == incoming }
    end
  end

  def change(action, actor, can_manage, params)
    case action
    when "offer_swap"
      offered = params[:offered]
      raise Discourse::InvalidParameters unless offerable?(actor, offered)
      offer = { "from" => actor, "offered" => offered }
      offers[SecureRandom.uuid] = offer unless offers.value?(offer)
    when "withdraw_offer", "claim_offer"
      offer = offers.fetch(params[:id]) { raise Discourse::InvalidParameters }
      from, offered = offer.values_at("from", "offered")
      if action == "withdraw_offer"
        raise Discourse::InvalidAccess unless actor == from
      else
        exchange!(from, offered, actor, params[:wanted])
      end
      offers.delete(params[:id])
    when "accept_swap", "decline_swap", "cancel_swap"
      proposal = swaps.fetch(params[:id]) { raise Discourse::InvalidParameters }
      from, offered, to, wanted = proposal.values_at("from", "offered", "to", "wanted")
      raise Discourse::InvalidAccess unless actor == (action == "cancel_swap" ? from : to)
      if action == "accept_swap"
        exchange!(from, offered, to, wanted)
      end
      swaps.delete(params[:id])
    when "pause", "remove_pause"
      raise Discourse::InvalidAccess unless @members.key?(actor)
      first, last = [params[:first], params[:last]].map { |date| valid_day(date) }
      raise Discourse::InvalidParameters if last < first
      pref = preferences[actor] ||= preference(actor)
      pauses = pref["pauses"] ||= []
      if action == "remove_pause"
        pauses.delete([first, last])
      else
        raise Discourse::InvalidParameters if first < @today
        pref["out"] = false
        pauses << [first, last] unless pauses.include?([first, last])
        release_bookings(actor) { |key| (first..last).cover?(key.split("/").first) }
      end
    when "block", "unblock"
      raise Discourse::InvalidAccess unless @members.key?(actor)
      pref = preferences[actor] ||= preference(actor)
      day = valid_day(params[:day])
      period = params[:period].to_s
      raise Discourse::InvalidParameters unless period.empty? || PERIODS.include?(period)
      if action == "block"
        raise Discourse::InvalidParameters unless days.include?(Date.iso8601(day).strftime("%A")) || shift_keys_on(day).any? { |key| sessions.key?(key) }
      end
      selected = period.empty? ? PERIODS : [period]
      existing = PERIODS.select { |p| blocked?(actor, "#{day}/#{p}") }
      result = action == "block" ? existing | selected : existing - selected
      pref["away"] -= [day] + PERIODS.map { |p| "#{day}/#{p}" }
      pref["away"].concat(result.size == PERIODS.size ? [day] : result.map { |p| "#{day}/#{p}" })
      release_bookings(actor) { |key| key.split("/").first == day && blocked?(actor, key) } if action == "block"
    when "cover"
      key = params[:shift].to_s
      shift = sessions.fetch(key) { raise Discourse::InvalidParameters }
      raise Discourse::InvalidAccess unless @members.key?(actor) && !blocked?(actor, key)
      raise Discourse::InvalidParameters unless upcoming_shift?(key) && !shift["closed"]
      return if shift["seats"].any? { |seat| seat["user"] == actor }
      seat = shift["seats"].find { |entry| !entry["user"] }
      raise Discourse::InvalidParameters unless seat
      seat["user"] = actor
    when "preference"
      raise Discourse::InvalidAccess unless @members.key?(actor)
      field = params[:field]
      choices = { "preferred_day" => days, "preferred_period" => %w[Morning Afternoon] }
      value = params[:value].to_s
      raise Discourse::InvalidParameters unless choices.key?(field) && (value.empty? || choices[field].include?(value))
      (preferences[actor] ||= preference(actor))[field] = value
    when "review_dates"
      raise Discourse::InvalidAccess unless @members.key?(actor)
      through = valid_day(params[:through])
      raise Discourse::InvalidParameters if through < @today
      (preferences[actor] ||= preference(actor))["through"] = through
    when "schedule"
      raise Discourse::InvalidAccess unless can_manage
      day = valid_day(params[:day])
      first = Date.iso8601(day)
      count = Integer(params[:weeks].to_s, exception: false)
      raise Discourse::InvalidParameters unless day >= @today && (1..52).cover?(count)
      new_keys = []
      (count * 7).times do |offset|
        date = first + offset
        next unless days.include?(date.strftime("%A"))
        next if sessions.key?(date.iso8601)
        PERIODS.each do |period|
          key = "#{date.iso8601}/#{period}"
          next if sessions.key?(key) || !upcoming_shift?(key)
          notes[week_start(date).iso8601] ||= ""
          new_keys << key
          sessions[key] = { "seats" => [{}, {}] }
        end
      end
      assign_new_shifts(new_keys)
    when "close_day", "reopen_day"
      raise Discourse::InvalidAccess unless can_manage
      day = valid_day(params[:day])
      keys = shift_keys_on(day).select { |key| (key != day || sessions.key?(key)) && upcoming_shift?(key) }
      if action == "close_day" && !sessions.key?(day)
        keys.each { |key| sessions[key] ||= { "seats" => [{}, {}] } }
        notes[week_start(Date.iso8601(day)).iso8601] ||= "" if keys.any?
      end
      shifts = keys.filter_map { |key| sessions[key] }
      raise Discourse::InvalidParameters, "No upcoming shifts on this date." if shifts.empty?
      shifts.each do |shift|
        shift["closed"] = action == "close_day"
        shift["seats"].each { |seat| seat["user"] = nil } if shift["closed"]
      end
    else
      raise Discourse::InvalidParameters
    end
    discard_invalid_swaps
  end

  private

  def shift_keys_on(day)
    [day, *PERIODS.map { |period| "#{day}/#{period}" }]
  end

  def offerable?(owner, key)
    shift = sessions[key]
    @members.key?(owner) && shift && !shift["closed"] && key.split("/").first >= @today &&
      shift["seats"].any? { |seat| seat["user"] == owner }
  end

  def exchange!(from, offered, to, wanted)
    raise Discourse::InvalidParameters unless swap_possible?(from, offered, to, wanted)
    sessions[offered]["seats"].find { |seat| seat["user"] == from }["user"] = to
    sessions[wanted]["seats"].find { |seat| seat["user"] == to }["user"] = from
  end

  def discard_invalid_swaps
    offers.delete_if { |_, offer| !offerable?(offer["from"], offer["offered"]) }
    swaps.delete_if { |_, p| !swap_possible?(*p.values_at("from", "offered", "to", "wanted")) }
  end

  def assign_new_shifts(keys)
    return if keys.empty?
    flow = LibraryRosterAllocator.new
    sink = flow.node
    load = workload
    weekly = Hash.new(0)
    sessions.each do |key, shift|
      next if shift["closed"]
      week = week_start(Date.iso8601(key.split("/").first))
      shift["seats"].each { |seat| weekly[[seat["user"], week]] += 1 if seat["user"] }
    end

    # Each weight makes its objective dominate all lower-priority costs.
    seats = keys.size * 2
    week_weight = 4 * seats + 1
    load_weight = week_weight * (seats * (weekly.values.max.to_i + 14) + 1)
    people = @members.keys.sort_by(&:to_i).to_h do |id|
      person = flow.node
      base = load.fetch(id)
      flow.connect(person, sink, seats, base[:rostered] * load_weight, load_weight)
      [id, person]
    end
    weeks = {}
    choices = {}
    keys.each do |key|
      date, period = key.split("/")
      day = Date.iso8601(date)
      week = week_start(day)
      weekday = day.strftime("%A")
      shift = flow.node
      choices[key] = people.filter_map do |id, person|
        next unless eligible?(id, key)
        group = [id, week]
        person_week = weeks[group] ||= begin
          n = flow.node
          flow.connect(n, person, seats, weekly[group] * week_weight, week_weight)
          n
        end
        pref = preference(id)
        penalty = [[pref["preferred_day"], weekday], [pref["preferred_period"], period]].sum do |wanted, actual|
          wanted.to_s.empty? ? 1 : (wanted == actual ? 0 : 2)
        end
        [id, flow.connect(shift, person_week, 1, penalty)]
      end
      2.times { break unless flow.fill(shift, sink) }
    end
    choices.each do |key, candidates|
      assigned = candidates.select { |_, edge| edge.capacity.zero? }.sort_by { |id, edge| [edge.cost, id.to_i] }.map(&:first)
      sessions[key]["seats"].zip(assigned) { |seat, id| seat["user"] = id if id }
    end
  end

  def release_bookings(actor)
    sessions.each do |key, shift|
      next unless yield(key) && upcoming_shift?(key)
      shift["seats"].each { |seat| seat["user"] = nil if seat["user"] == actor }
    end
  end

  def eligible?(id, key)
    @members.key?(id) && !paused?(id, key.split("/").first) && !blocked?(id, key)
  end

  def valid_day(value)
    return value if value.is_a?(String) && value.match?(/\A\d{4}-\d{2}-\d{2}\z/) && Date.iso8601(value)
    raise Discourse::InvalidParameters
  rescue Date::Error
    raise Discourse::InvalidParameters
  end
end
