# frozen_string_literal: true

require "securerandom"
require_relative "library_roster_allocator"

class LibraryRoster
  class GuestLinkConflict < StandardError; end

  attr_reader :guests, :members, :sessions, :preferences, :notes, :days, :swaps, :offers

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
    @guests = state["guests"] ||= {}
    @members = members.merge(guests)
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

  def compatible_pair?(ids)
    team = ids.compact
    team.all? do |id|
      pref = preference(id)
      pref["partner_mode"] != "only" || team.include?(pref["partner_id"])
    end
  end

  def upcoming_shift?(key)
    day = key.split("/").first
    day > @today || (day == @today && !@shift_started&.call(key))
  end

  def eligible?(id, key)
    @members.key?(id) && !paused?(id, key.split("/").first) && !blocked?(id, key)
  end

  def swap_possible?(from, offered, to, wanted)
    return false if from == to || offered == wanted
    [[from, offered, to], [to, wanted, from]].all? do |owner, key, incoming|
      shift = sessions[key]
      next false unless shift && !shift["closed"]
      upcoming_shift?(key) && eligible?(incoming, key) &&
        shift["seats"].any? { |seat| seat["user"] == owner } &&
        shift["seats"].none? { |seat| seat["user"] == incoming } &&
        compatible_pair?(shift["seats"].map { |seat| seat["user"] == owner ? incoming : seat["user"] })
    end
  end

  def reminder_recipients(key)
    shift = sessions.fetch(key)
    return [] if shift["closed"]
    shift["seats"].filter_map do |seat|
      id = seat["user"]
      id if eligible?(id, key) && preference(id)["shift_reminders"] == true
    end.uniq - Array(shift["reminded"])
  end

  def swap_alert_recipients(offer, future_keys)
    owner, offered = offer.values_at("from", "offered")
    return [] if !future_keys.include?(offered)
    future_keys.flat_map do |wanted|
      sessions.fetch(wanted)["seats"].filter_map do |seat|
        id = seat["user"]
        id if id && preference(id)["swap_alerts"] == true && swap_possible?(owner, offered, id, wanted)
      end
    end.uniq
  end

  def change(action, actor, can_manage, params)
    case action
    when "add_guest"
      raise Discourse::InvalidAccess unless can_manage
      name = params[:name].to_s.strip
      unless name.length.between?(1, 80) && name.match?(/\A[\p{L}\p{N}][\p{L}\p{M}\p{N} .’'\-]*\z/u)
        raise Discourse::InvalidParameters, "Enter a name using letters, numbers, spaces or name punctuation."
      end
      raise Discourse::InvalidParameters, "That name is already on the roster." if members.values.any? { |existing| existing.casecmp?(name) }
      id = "guest-#{SecureRandom.uuid}"
      members[id] = guests[id] = name
    when "guest_block", "guest_unblock", "link_guest"
      raise Discourse::InvalidAccess unless can_manage
      guest = params[:guest]
      raise Discourse::InvalidParameters unless guests.key?(guest)
      if action == "link_guest"
        link_guest(guest, params[:account])
      else
        change(action.delete_prefix("guest_"), guest, false, params)
      end
    when "offer_swap"
      offered = params[:offered]
      raise Discourse::InvalidParameters unless offerable?(actor, offered)
      offer = { "from" => actor, "offered" => offered }
      offer["auto_accept"] = false if params[:auto_accept] == "0"
      unless offers.values.any? { |existing| existing.values_at("from", "offered") == [actor, offered] }
        offers[SecureRandom.uuid] = offer
      end
    when "withdraw_offer", "claim_offer"
      offer = offers.fetch(params[:id]) { raise Discourse::InvalidParameters }
      from, offered = offer.values_at("from", "offered")
      if action == "withdraw_offer"
        raise Discourse::InvalidAccess unless actor == from
      elsif offer["auto_accept"] == false
        wanted = params[:wanted]
        raise Discourse::InvalidParameters unless swap_possible?(from, offered, actor, wanted)
        proposal = { "from" => actor, "offered" => wanted, "to" => from, "wanted" => offered, "offer_id" => params[:id] }
        swaps[SecureRandom.uuid] = proposal unless swaps.value?(proposal)
        return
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
        pauses << [first, last] if !pauses.include?([first, last])
        advance_reviewed_through(actor, last)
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
      if action == "block"
        advance_reviewed_through(actor, day)
        release_bookings(actor) { |key| key.split("/").first == day && blocked?(actor, key) }
      end
    when "cover"
      key = params[:shift].to_s
      shift = sessions.fetch(key) { raise Discourse::InvalidParameters }
      raise Discourse::InvalidAccess unless eligible?(actor, key)
      raise Discourse::InvalidParameters unless upcoming_shift?(key) && !shift["closed"]
      return if shift["seats"].any? { |seat| seat["user"] == actor }
      seat = shift["seats"].find { |entry| !entry["user"] }
      raise Discourse::InvalidParameters unless seat && compatible_pair?(shift["seats"].filter_map { |entry| entry["user"] } + [actor])
      seat["user"] = actor
      advance_reviewed_through(actor, key.split("/").first)
    when "volunteer"
      day = valid_day(params[:day])
      period = params[:period].to_s
      raise Discourse::InvalidParameters unless PERIODS.include?(period)
      date = Date.iso8601(day)
      raise Discourse::InvalidParameters unless days.include?(date.strftime("%A"))
      key = "#{day}/#{period}"
      raise Discourse::InvalidAccess unless eligible?(actor, key)
      raise Discourse::InvalidParameters unless upcoming_shift?(key) && !sessions.key?(day)
      shift = sessions[key] ||= { "seats" => [{}, {}], "volunteered" => true }
      raise Discourse::InvalidParameters if shift["closed"]
      return if shift["seats"].any? { |seat| seat["user"] == actor }
      seat = shift["seats"].find { |entry| !entry["user"] }
      raise Discourse::InvalidParameters unless seat && compatible_pair?(shift["seats"].filter_map { |entry| entry["user"] } + [actor])
      notes[week_start(date).iso8601] ||= ""
      seat["user"] = actor
      advance_reviewed_through(actor, day)
    when "notification_preferences"
      raise Discourse::InvalidAccess unless @members.key?(actor)
      pref = preferences[actor] ||= preference(actor)
      pref["shift_reminders"] = params[:shift_reminders] == "1"
      pref["swap_alerts"] = params[:swap_alerts] == "1"
    when "partner_preference"
      raise Discourse::InvalidAccess unless @members.key?(actor)
      mode = params[:partner_mode]
      partner = params[:partner_id].to_s
      raise Discourse::InvalidParameters if !%w[none prefer only].include?(mode)
      raise Discourse::InvalidParameters if mode != "none" && (!@members.key?(partner) || partner == actor)
      pref = preferences[actor] ||= preference(actor)
      if mode == "none"
        pref.delete("partner_mode")
        pref.delete("partner_id")
      else
        pref.merge!("partner_mode" => mode, "partner_id" => partner)
      end
    when "preference"
      raise Discourse::InvalidAccess unless @members.key?(actor)
      field = params[:field]
      choices = {
        "preferred_day" => days,
        "preferred_period" => %w[Morning Afternoon],
        "max_shifts_per_week" => %w[1 2 3],
        "consecutive_weekends" => %w[allow],
      }
      value = params[:value].to_s
      raise Discourse::InvalidParameters if !choices.key?(field) || (!value.empty? && !choices[field].include?(value))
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
        next if !days.include?(date.strftime("%A"))
        next if sessions.key?(date.iso8601)
        PERIODS.each do |slot|
          shift_key = "#{date.iso8601}/#{slot}"
          next unless upcoming_shift?(shift_key)
          existing = sessions[shift_key]
          if existing
            next unless existing["volunteered"] && !existing["closed"] && existing["seats"].any? { |s| s["user"].nil? }
            new_keys << shift_key
          else
            notes[week_start(date).iso8601] ||= ""
            new_keys << shift_key
            sessions[shift_key] = { "seats" => [{}, {}] }
          end
        end
      end
      assign_new_shifts(new_keys)
    when "assign_seat"
      raise Discourse::InvalidAccess unless can_manage
      key = params[:shift].to_s
      shift = sessions.fetch(key) { raise Discourse::InvalidParameters }
      raise Discourse::InvalidParameters unless upcoming_shift?(key) && !shift["closed"]
      idx = Integer(params[:seat].to_s, exception: false)
      raise Discourse::InvalidParameters unless idx && idx >= 0 && idx < shift["seats"].length
      assignee = params[:user].to_s
      if assignee.empty?
        shift["seats"][idx]["user"] = nil
      else
        raise Discourse::InvalidParameters unless @members.key?(assignee)
        raise Discourse::InvalidParameters if shift["seats"].each_with_index.any? { |s, i| i != idx && s["user"] == assignee }
        shift["seats"][idx]["user"] = assignee
      end
    when "close_day", "reopen_day"
      raise Discourse::InvalidAccess unless can_manage
      day = valid_day(params[:day])
      keys = shift_keys_on(day).select { |shift_key| (shift_key != day || sessions.key?(shift_key)) && upcoming_shift?(shift_key) }
      if action == "close_day" && !sessions.key?(day)
        keys.each { |shift_key| sessions[shift_key] ||= { "seats" => [{}, {}] } }
        notes[week_start(Date.iso8601(day)).iso8601] ||= "" if keys.any?
      end
      shifts = keys.filter_map { |shift_key| sessions[shift_key] }
      raise Discourse::InvalidParameters, "No upcoming shifts on this date." if shifts.empty?
      shifts.each do |session|
        session["closed"] = action == "close_day"
        session["seats"].each { |entry| entry["user"] = nil } if session["closed"]
      end
    else
      raise Discourse::InvalidParameters
    end
    discard_invalid_swaps
  end

  private

  def link_guest(guest, account)
    raise Discourse::InvalidParameters unless members.key?(account) && !guests.key?(account)
    conflicts = sessions.filter_map do |key, shift|
      day = key.split("/").first
      next if day < @today || shift["closed"]
      users = shift["seats"].map { |seat| seat["user"] }
      if (users.include?(guest) && (paused?(account, day) || blocked?(account, key))) ||
           (users.include?(account) && blocked?(guest, key))
        key.tr("/", " ")
      end
    end
    if conflicts.any?
      raise GuestLinkConflict, "Resolve unavailable bookings before linking. First conflict: #{conflicts.min}."
    end

    sessions.each_value do |shift|
      seats = shift["seats"]
      old = seats.find { |s| s["user"] == guest }
      next unless old
      existing = seats.find { |s| s["user"] == account }
      if existing
        old.delete("user")
      else
        old["user"] = account
      end
    end
    if prefs = preferences.delete(guest)
      account_pref = preferences[account] ||= preference(account)
      account_pref["away"] |= prefs.fetch("away", [])
    end
    preferences.each do |id, pref|
      next unless pref["partner_id"] == guest
      if id == account
        pref.delete("partner_id")
        pref.delete("partner_mode")
      else
        pref["partner_id"] = account
      end
    end
    guests.delete(guest)
    members.delete(guest)
  end

  def shift_keys_on(day)
    [day, *PERIODS.map { |period| "#{day}/#{period}" }]
  end

  def offerable?(owner, key)
    shift = sessions[key]
    @members.key?(owner) && shift && !shift["closed"] && upcoming_shift?(key) &&
      shift["seats"].any? { |seat| seat["user"] == owner }
  end

  def exchange!(from, offered, to, wanted)
    raise Discourse::InvalidParameters unless swap_possible?(from, offered, to, wanted)
    sessions[offered]["seats"].find { |seat| seat["user"] == from }["user"] = to
    sessions[wanted]["seats"].find { |seat| seat["user"] == to }["user"] = from
  end

  def discard_invalid_swaps
    offers.delete_if { |_, offer| !offerable?(offer["from"], offer["offered"]) }
    swaps.delete_if do |_, p|
      (p["offer_id"] && !offers.key?(p["offer_id"])) || !swap_possible?(*p.values_at("from", "offered", "to", "wanted"))
    end
  end

  def assign_new_shifts(keys)
    return if keys.empty?
    load = workload
    weekly = Hash.new(0)
    sessions.each do |key, shift|
      next if shift["closed"]
      week = week_start(Date.iso8601(key.split("/").first))
      shift["seats"].each { |seat| weekly[[seat["user"], week]] += 1 if seat["user"] }
    end

    modes = @members.keys.map { |id| preference(id)["partner_mode"] }
    paired = assign_pairs(keys, load, weekly.dup) if modes.any?
    plan = if modes.include?("only")
      paired
    else
      flow_plan = allocate_seats(keys, load, weekly)
      paired ? [paired, flow_plan].min_by { |option| allocation_score(option, load, weekly) } : flow_plan
    end
    plan = reduce_consecutive_weekends(plan, load, weekly)
    plan.each do |key, team|
      open_seats = sessions[key]["seats"].select { |seat| seat["user"].nil? }
      open_seats.zip(team) { |seat, id| seat["user"] = id if id }
    end
  end

  def allocate_seats(keys, load, weekly)
    flow = LibraryRosterAllocator.new
    sink = flow.node
    # Each weight makes its objective dominate all lower-priority costs.
    seats = keys.size * 2
    week_weight = 4 * seats + 1
    load_weight = 2 * week_weight * (seats * (weekly.values.max.to_i + 14) + 1)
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
      existing_users = sessions[key]["seats"].filter_map { |s| s["user"] }
      needed = sessions[key]["seats"].count { |s| s["user"].nil? }
      choices[key] = people.filter_map do |id, person|
        next if existing_users.include?(id) || !eligible?(id, key)
        group = [id, week]
        person_week = weeks[group] ||= begin
          n = flow.node
          limit = max_shifts_per_week(id)
          if limit
            within = [limit - weekly[group], 0].max
            flow.connect(n, person, within, weekly[group] * week_weight, week_weight) if within > 0
            overflow_start = [weekly[group], limit].max
            flow.connect(n, person, seats - within, overflow_start * week_weight * 2, week_weight * 2) if seats > within
          else
            flow.connect(n, person, seats, weekly[group] * week_weight, week_weight)
          end
          n
        end
        penalty = preference_cost(id, weekday, period)
        [id, flow.connect(shift, person_week, 1, penalty)]
      end
      needed.times { break unless flow.fill(shift, sink) }
    end
    choices.transform_values do |candidates|
      candidates.select { |_, edge| edge.capacity.zero? }.sort_by { |id, edge| [edge.cost, id.to_i] }.map(&:first)
    end
  end

  def preference_cost(id, weekday, period)
    pref = preference(id)
    [[pref["preferred_day"], weekday], [pref["preferred_period"], period]].sum do |wanted, actual|
      wanted.to_s.empty? ? 1 : (wanted == actual ? 0 : 2)
    end
  end

  def assign_pairs(keys, load, weekly)
    totals = load.transform_values { |row| row[:rostered] }
    ids = @members.keys.sort_by(&:to_i)
    candidates = keys.to_h { |key| [key, ids.select { |id| eligible?(id, key) }] }
    keys.sort_by.with_index { |key, index| [candidates[key].size, index] }.to_h do |key|
      date, period = key.split("/")
      day = Date.iso8601(date)
      week = week_start(day)
      available = candidates[key]
      costs = available.to_h { |id| [id, preference_cost(id, day.strftime("%A"), period)] }
      pair = available.combination(2).lazy.select { |team| compatible_pair?(team) }
      score = lambda do |team|
        matches = team.count { |id| preference(id)["partner_mode"] == "prefer" && team.include?(preference(id)["partner_id"]) }
        over_limit = team.count { |id| (limit = max_shifts_per_week(id)) && weekly[[id, week]] >= limit }
        consecutive = team.count { |id| avoid_consecutive_weekends?(id) && weekly[[id, week]] == 0 && (weekly[[id, week - 7]] > 0 || weekly[[id, week + 7]] > 0) }
        [team.sum { |id| totals[id] }, over_limit, team.sum { |id| weekly[[id, week]] }, consecutive, -matches, team.sum { |id| costs[id] }]
      end
      chosen = pair.min_by(&score) || available.combination(1).select { |team| compatible_pair?(team) }.min_by(&score) || []
      chosen.each do |id|
        totals[id] += 1
        weekly[[id, week]] += 1
      end
      [key, chosen]
    end
  end

  def allocation_score(plan, load, weekly)
    totals = load.transform_values { |row| row[:rostered] }
    weeks = weekly.dup
    matches = 0
    cost = 0
    over_limit = 0
    weekly_cost = 0
    plan.each do |key, team|
      date, period = key.split("/")
      day = Date.iso8601(date)
      week = week_start(day)
      team.each do |id|
        totals[id] += 1
        k = weeks[[id, week]]
        limit = max_shifts_per_week(id)
        over_limit += 1 if limit && k >= limit
        weekly_cost += (limit && k >= limit) ? k * 2 : k
        weeks[[id, week]] += 1
        matches += 1 if team.include?(preference(id)["partner_id"])
        cost += preference_cost(id, day.strftime("%A"), period)
      end
    end
    consecutive = weeks.count { |(id, week), count| avoid_consecutive_weekends?(id) && count > 0 && weeks[[id, week + 7]] > 0 }
    [totals.values.sum { |n| n * n }, weekly_cost, consecutive, -matches, cost]
  end

  def avoid_consecutive_weekends?(id)
    preference(id)["consecutive_weekends"] != "allow"
  end

  def reduce_consecutive_weekends(plan, load, weekly)
    keys = plan.keys
    return plan if keys.size < 2
    best = plan.transform_values(&:dup)
    best_score = allocation_score(best, load, weekly)
    loop do
      improved = false
      keys.each_with_index do |k1, i|
        keys[(i + 1)..].each do |k2|
          t1 = best[k1]
          t2 = best[k2]
          t1.each_with_index do |u, idx1|
            t2.each_with_index do |v, idx2|
              next if u == v || t1.include?(v) || t2.include?(u)
              next unless eligible?(v, k1) && eligible?(u, k2)
              nt1 = t1.dup.tap { |t| t[idx1] = v }
              nt2 = t2.dup.tap { |t| t[idx2] = u }
              next unless compatible_pair?(nt1) && compatible_pair?(nt2)
              best[k1], best[k2] = nt1, nt2
              candidate_score = allocation_score(best, load, weekly)
              if (candidate_score <=> best_score) < 0
                best_score = candidate_score
                improved = true
                break
              else
                best[k1], best[k2] = t1, t2
              end
            end
            break if improved
          end
          break if improved
        end
        break if improved
      end
      break unless improved
    end
    best
  end

  def max_shifts_per_week(id)
    Integer(preference(id)["max_shifts_per_week"].to_s, exception: false)
  end

  def release_bookings(actor)
    sessions.each do |key, shift|
      next unless yield(key) && upcoming_shift?(key)
      shift["seats"].each { |seat| seat["user"] = nil if seat["user"] == actor }
    end
  end

  def advance_reviewed_through(actor, day)
    return if guests.key?(actor) || day < @today
    pref = preferences[actor] ||= preference(actor)
    pref["through"] = day if pref["through"].to_s < day
  end

  def valid_day(value)
    return value if value.is_a?(String) && value.match?(/\A\d{4}-\d{2}-\d{2}\z/) && Date.iso8601(value)
    raise Discourse::InvalidParameters
  rescue Date::Error
    raise Discourse::InvalidParameters
  end
end
