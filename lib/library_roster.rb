# frozen_string_literal: true

require "securerandom"
require_relative "library_roster_allocator"

class LibraryRoster
  class GuestLinkConflict < StandardError; end

  attr_reader :guests, :members, :sessions, :preferences, :notes, :days, :swaps, :offers, :swap_history, :swap_notices

  def initialize(state, members, today, shift_started: nil)
    @state = state
    @days = state.fetch("roster_days", %w[Saturday Sunday])
    @weekday_defaults = state.fetch("weekday_defaults", @days)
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
    @swap_history = state["swap_history"] ||= []
    @swap_notices = state["swap_notices"] ||= {}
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
    @state["weekday_defaults"] ||= @weekday_defaults
    @days = @state["roster_days"] = chosen.uniq
  end

  def published_through
    sessions.filter_map do |key, shift|
      next if shift["closed"] || shift["advance_signup"] || shift["volunteered"] || !upcoming_shift?(key)
      key.split("/").first
    end.max
  end

  def preference(id)
    preferences.fetch(id, { "away" => [], "out" => false })
  end

  def shift_available?(id, weekday, period = nil)
    return true if guests.key?(id)
    avail = preference(id).fetch("weekday_availability", {})
    if period
      avail.fetch("#{weekday}/#{period}") { avail.fetch(weekday) { @weekday_defaults.include?(weekday) } }
    else
      PERIODS.any? { |p| shift_available?(id, weekday, p) }
    end
  end

  def weekday_available?(id, weekday)
    shift_available?(id, weekday)
  end

  def available_on_date?(id, day)
    !paused?(id, day) && weekday_available?(id, Date.iso8601(day).strftime("%A"))
  end

  def paused?(id, day)
    pref = preference(id)
    return true if pref["guest_from"] && !pref["guest_from"].empty? && day < pref["guest_from"]
    return true if pref["guest_through"] && !pref["guest_through"].empty? && day > pref["guest_through"]
    pref["out"] || Array(pref["pauses"]).any? { |first, last| first <= day && day <= last }
  end

  PERIODS = %w[Morning Afternoon].freeze

  def blocked?(id, key)
    day, period = key.split("/")
    away = preference(id)["away"]
    away.include?(day) || (period ? away.include?(key) : PERIODS.any? { |p| away.include?("#{day}/#{p}") })
  end

  def unavailable_for_upcoming_shifts
    sessions.filter_map do |key, shift|
      next if shift["closed"] || !upcoming_shift?(key)
      assigned = shift["seats"].filter_map { |seat| seat["user"] }
      names = members.filter_map { |id, name| name unless assigned.include?(id) || eligible?(id, key) }
      next if names.empty?
      day, period = key.split("/")
      [day, period, names.sort_by(&:downcase)]
    end.sort_by { |day, period, _| [day, PERIODS.index(period) || -1] }
  end

  def workload
    counts = @members.keys.to_h { |id| [id, { rostered: 0, upcoming: 0, first_day: nil, rate: 0.0 }] }
    shift_days = []
    sessions.each do |key, shift|
      next if shift["closed"]
      day = key.split("/").first
      shift_days << day
      upcoming = upcoming_shift?(key)
      shift["seats"].each do |seat|
        row = counts[seat["user"]]
        next unless row
        row[:rostered] += 1
        row[:upcoming] += 1 if upcoming
        row[:first_day] = day if row[:first_day].nil? || day < row[:first_day]
      end
    end
    counts.each_value do |row|
      next unless row[:first_day]
      since_joined = shift_days.count { |day| day >= row[:first_day] }
      row[:rate] = (row[:rostered] * 100.0 / since_joined).round(1) if since_joined.positive?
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

  def calendar_periods(actor, day)
    return [] unless members.key?(actor) && !sessions.key?(day)
    open_day = days.include?(Date.iso8601(day).strftime("%A"))
    PERIODS.select do |period|
      key = "#{day}/#{period}"
      shift = sessions[key]
      upcoming_shift?(key) && (shift || open_day) && !shift&.dig("closed") &&
        !Array(shift&.dig("seats")).any? { |entry| entry["user"] == actor }
    end
  end

  def available_to_volunteer?(id, key)
    @members.key?(id) && !paused?(id, key.split("/").first) && !blocked?(id, key)
  end

  def eligible?(id, key)
    day, period = key.split("/")
    weekday = Date.iso8601(day).strftime("%A")
    @members.key?(id) && !paused?(id, day) && shift_available?(id, weekday, period) && !blocked?(id, key)
  end

  def swap_possible?(from, offered, to, wanted)
    return false if from == to || offered == wanted
    [[from, offered, to], [to, wanted, from]].all? do |owner, key, incoming|
      volunteer_possible?(owner, key, incoming)
    end
  end

  def volunteer_possible?(owner, key, incoming)
    return false if owner == incoming || guests.key?(owner) || guests.key?(incoming)
    shift = sessions[key]
    return false unless shift && !shift["closed"]
    upcoming_shift?(key) && eligible?(incoming, key) &&
      shift["seats"].any? { |seat| seat["user"] == owner } &&
      shift["seats"].none? { |seat| seat["user"] == incoming } &&
      compatible_pair?(shift["seats"].map { |seat| seat["user"] == owner ? incoming : seat["user"] })
  end

  def pending_offer_proposal?(offer_id, actor)
    swaps.values.any? { |proposal| proposal["offer_id"] == offer_id && proposal["from"] == actor }
  end

  def rejected_offer?(offer_id, actor)
    offer = offers[offer_id]
    offer && Array(offer["rejected_by"]).include?(actor)
  end

  def offer_actionable_for?(offer, actor)
    owner, offered = offer.values_at("from", "offered")
    return false if owner == actor || !@members.key?(actor) || guests.key?(actor)
    return true if volunteer_possible?(owner, offered, actor)
    sessions.any? do |key, shift|
      shift["seats"].any? { |seat| seat["user"] == actor } && swap_possible?(owner, offered, actor, key)
    end
  end

  def reminder_recipients(key)
    shift = sessions.fetch(key)
    return [] if shift["closed"]
    day = key.split("/").first
    shift["seats"].filter_map do |seat|
      id = seat["user"]
      id if @members.key?(id) && !paused?(id, day) && !blocked?(id, key) && preference(id)["shift_reminders"] == true
    end.uniq - Array(shift["reminded"])
  end

  def swap_alert_recipients(offer, future_keys)
    owner, offered = offer.values_at("from", "offered")
    return [] if !future_keys.include?(offered)
    swappers = future_keys.flat_map do |wanted|
      sessions.fetch(wanted)["seats"].filter_map do |seat|
        id = seat["user"]
        id if id && preference(id)["swap_alerts"] == true && swap_possible?(owner, offered, id, wanted)
      end
    end
    volunteers = @members.keys.select do |id|
      preference(id)["swap_alerts"] == true && volunteer_possible?(owner, offered, id)
    end
    (swappers + volunteers).uniq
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
    when "guest_block", "guest_unblock", "guest_preferences", "link_guest"
      raise Discourse::InvalidAccess unless can_manage
      guest = params[:guest]
      raise Discourse::InvalidParameters unless guests.key?(guest)
      if action == "link_guest"
        link_guest(guest, params[:account])
      elsif action == "guest_preferences"
        pref = preferences[guest] ||= preference(guest)
        from = params[:guest_from].to_s.strip
        through = params[:guest_through].to_s.strip
        [from, through].each do |d|
          next if d.empty?
          parsed = Date.iso8601(d) rescue nil
          raise Discourse::InvalidParameters, "Use YYYY-MM-DD dates for the guesting window." unless parsed && parsed.iso8601 == d
        end
        if !from.empty? && !through.empty? && from > through
          raise Discourse::InvalidParameters, "Guesting end date must be on or after the start date."
        end
        from.empty? ? pref.delete("guest_from") : pref["guest_from"] = from
        through.empty? ? pref.delete("guest_through") : pref["guest_through"] = through
        day = params[:day].to_s
        day.empty? ? pref.delete("preferred_day") : pref["preferred_day"] = day if day.empty? || days.include?(day)
        period = params[:period].to_s
        period.empty? ? pref.delete("preferred_period") : pref["preferred_period"] = period if period.empty? || PERIODS.include?(period)
        weekend = params[:weekend].to_s
        if weekend.empty? || weekend == "none"
          pref["max_shifts_per_week"] = "none"
        elsif %w[1 2 3].include?(weekend)
          pref["max_shifts_per_week"] = weekend
        end
      else
        change(action.delete_prefix("guest_"), guest, false, params)
      end
    when "member_preferences"
      raise Discourse::InvalidAccess unless can_manage
      member = params[:member].to_s
      raise Discourse::InvalidParameters unless members.key?(member) && !guests.key?(member)
      pref = preferences[member] ||= preference(member)
      day = params[:day].to_s
      day.empty? ? pref.delete("preferred_day") : pref["preferred_day"] = day if day.empty? || days.include?(day)
      period = params[:period].to_s
      period.empty? ? pref.delete("preferred_period") : pref["preferred_period"] = period if period.empty? || PERIODS.include?(period)
      weekend = params[:weekend].to_s
      if weekend.empty? || weekend == "none"
        pref["max_shifts_per_week"] = "none"
      elsif %w[1 2 3].include?(weekend)
        pref["max_shifts_per_week"] = weekend
      end
      case params[:consecutive].to_s
      when "allow", "ok" then pref["consecutive_weekends"] = "allow"
      when "avoid", "" then pref.delete("consecutive_weekends")
      end
    when "offer_swap"
      offered = params[:offered]
      raise Discourse::InvalidParameters unless offerable?(actor, offered)
      offer = { "from" => actor, "offered" => offered }
      offer["auto_accept"] = false if params[:auto_accept] == "0"
      unless offers.values.any? { |existing| existing.values_at("from", "offered") == [actor, offered] }
        offers[SecureRandom.uuid] = offer
        record_swap_patch("offer_swap", actor: actor, from: actor, offered: offered)
      end
    when "propose_swap"
      offered = params[:offered].to_s
      target = params[:target].to_s
      to, wanted = target.empty? ? [params[:to].to_s, params[:wanted].to_s] : target.split("|", 2)
      raise Discourse::InvalidParameters, "That swap is no longer available." unless swap_possible?(actor, offered, to, wanted)
      proposal = { "from" => actor, "offered" => offered, "to" => to, "wanted" => wanted }
      unless swaps.value?(proposal)
        swaps[SecureRandom.uuid] = proposal
        record_swap_patch("propose_swap", actor: actor, from: actor, to: to, offered: offered, wanted: wanted)
      end
    when "reject_offer"
      raise Discourse::InvalidAccess unless @members.key?(actor)
      offer = offers.fetch(params[:id]) { raise Discourse::InvalidParameters }
      raise Discourse::InvalidAccess if actor == offer["from"]
      raise Discourse::InvalidParameters unless offer_actionable_for?(offer, actor)
      raise Discourse::InvalidParameters, "Withdraw your pending request before rejecting this offer." if pending_offer_proposal?(params[:id], actor)
      offer["rejected_by"] = Array(offer["rejected_by"]) | [actor]
      if !offer["exhausted_notified"] && offer_exhausted?(offer)
        offer["exhausted_notified"] = true
        add_swap_notice(offer["from"], with_id: actor, gave: offer["offered"], took: nil, kind: "offer_exhausted")
      end
    when "withdraw_offer", "claim_offer", "volunteer_offer"
      offer = offers.fetch(params[:id]) { raise Discourse::InvalidParameters }
      from, offered = offer.values_at("from", "offered")
      raise Discourse::InvalidParameters, "This swap offer was rejected." if action != "withdraw_offer" && rejected_offer?(params[:id], actor)
      if action == "withdraw_offer"
        raise Discourse::InvalidAccess unless actor == from
        record_swap_patch("withdraw_offer", actor: actor, from: from, offered: offered)
        swaps.each_value do |pending|
          next unless pending["offer_id"] == params[:id]
          if pending["volunteer"]
            add_swap_notice(pending["from"], with_id: from, gave: nil, took: pending["wanted"], kind: "withdrawn_volunteer")
          else
            add_swap_notice(pending["from"], with_id: from, gave: pending["offered"], took: pending["wanted"], kind: "withdrawn_swap")
          end
        end
      elsif action == "volunteer_offer"
        raise Discourse::InvalidParameters unless volunteer_possible?(from, offered, actor)
        if offer["auto_accept"] == false
          proposal = { "from" => actor, "to" => from, "wanted" => offered, "offer_id" => params[:id], "volunteer" => true }
          unless swaps.value?(proposal)
            raise Discourse::InvalidParameters, "You already have a pending request for this offer." if pending_offer_proposal?(params[:id], actor)
            swaps[SecureRandom.uuid] = proposal
            record_swap_patch("propose_volunteer", actor: actor, from: actor, to: from, offered: nil, wanted: offered)
          end
          return
        end
        volunteer_exchange!(from, offered, actor)
        record_swap_patch("volunteer_offer", actor: actor, from: from, to: actor, offered: offered)
        add_swap_notice(from, with_id: actor, gave: offered, took: nil, kind: "volunteer")
      elsif offer["auto_accept"] == false
        wanted = params[:wanted]
        raise Discourse::InvalidParameters unless swap_possible?(from, offered, actor, wanted)
        proposal = { "from" => actor, "offered" => wanted, "to" => from, "wanted" => offered, "offer_id" => params[:id] }
        unless swaps.value?(proposal)
          raise Discourse::InvalidParameters, "You already have a pending request for this offer." if pending_offer_proposal?(params[:id], actor)
          swaps[SecureRandom.uuid] = proposal
          record_swap_patch("propose_swap", actor: actor, from: actor, to: from, offered: wanted, wanted: offered)
        end
        return
      else
        exchange!(from, offered, actor, params[:wanted])
        record_swap_patch("claim_offer", actor: actor, from: from, to: actor, offered: offered, wanted: params[:wanted])
        add_swap_notice(from, with_id: actor, gave: offered, took: params[:wanted])
      end
      offers.delete(params[:id])
    when "accept_swap", "decline_swap", "cancel_swap"
      proposal = swaps.fetch(params[:id]) { raise Discourse::InvalidParameters }
      from, offered, to, wanted = proposal.values_at("from", "offered", "to", "wanted")
      raise Discourse::InvalidAccess unless actor == (action == "cancel_swap" ? from : to)
      if action == "accept_swap"
        if proposal["volunteer"]
          volunteer_exchange!(to, wanted, from)
          add_swap_notice(from, with_id: to, gave: nil, took: wanted, kind: "volunteer")
        else
          exchange!(from, offered, to, wanted)
          add_swap_notice(from, with_id: to, gave: offered, took: wanted)
        end
      elsif action == "cancel_swap"
        if proposal["volunteer"]
          add_swap_notice(to, with_id: from, gave: wanted, took: nil, kind: "cancelled_volunteer")
        else
          add_swap_notice(to, with_id: from, gave: wanted, took: offered, kind: "cancelled_swap")
        end
      end
      record_action = if proposal["volunteer"]
        { "accept_swap" => "accept_volunteer", "decline_swap" => "decline_volunteer", "cancel_swap" => "cancel_volunteer" }.fetch(action)
      else
        action
      end
      record_swap_patch(record_action, actor: actor, from: from, to: to, offered: offered, wanted: wanted)
      swaps.delete(params[:id])
    when "dismiss_swap_notice"
      raise Discourse::InvalidAccess unless @members.key?(actor)
      list = swap_notices[actor]
      if list
        list.reject! { |n| n["id"] == params[:id].to_s }
        swap_notices.delete(actor) if list.empty?
      end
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
      if params[:calendar_toggle] == "1" && (selected - calendar_periods(actor, day)).any?
        raise Discourse::InvalidParameters, "This shift has changed. Refresh the calendar."
      end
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
      raise Discourse::InvalidAccess unless available_to_volunteer?(actor, key)
      raise Discourse::InvalidParameters unless upcoming_shift?(key) && !shift["closed"]
      raise Discourse::InvalidParameters, "The roster was published. Confirm the published shift to volunteer." if params[:advance] == "1" && !shift["advance_signup"]
      return if shift["seats"].any? { |seat| seat["user"] == actor }
      seat = shift["seats"].find { |entry| !entry["user"] }
      raise Discourse::InvalidParameters unless seat && compatible_pair?(shift["seats"].filter_map { |entry| entry["user"] } + [actor])
      seat.delete("automatic")
      seat["user"] = actor
      advance_reviewed_through(actor, key.split("/").first)
    when "volunteer"
      day = valid_day(params[:day])
      period = params[:period].to_s
      raise Discourse::InvalidParameters if !PERIODS.include?(period)
      date = Date.iso8601(day)
      raise Discourse::InvalidParameters if !days.include?(date.strftime("%A"))
      key = "#{day}/#{period}"
      raise Discourse::InvalidAccess unless available_to_volunteer?(actor, key)
      raise Discourse::InvalidParameters unless upcoming_shift?(key) && !sessions.key?(day)
      shift = sessions[key] ||= { "seats" => [{}, {}], "advance_signup" => true }
      raise Discourse::InvalidParameters if shift["closed"]
      raise Discourse::InvalidParameters, "This shift is published. Confirm it in the roster table." if params[:advance] == "1" && !shift["advance_signup"]
      return if shift["seats"].any? { |entry| entry["user"] == actor }
      seat = shift["seats"].find { |entry| !entry["user"] }
      raise Discourse::InvalidParameters unless seat && compatible_pair?(shift["seats"].filter_map { |entry| entry["user"] } + [actor])
      notes[week_start(date).iso8601] ||= ""
      seat.delete("automatic")
      seat["user"] = actor
      advance_reviewed_through(actor, day)
    when "withdraw_signup"
      key = params[:shift].to_s
      shift = sessions[key]
      raise Discourse::InvalidParameters unless shift && shift["advance_signup"] && upcoming_shift?(key) && !shift["closed"]
      seat = shift["seats"].find { |entry| entry["user"] == actor }
      raise Discourse::InvalidAccess unless seat
      seat["user"] = nil
    when "notification_preferences"
      raise Discourse::InvalidAccess unless @members.key?(actor)
      pref = preferences[actor] ||= preference(actor)
      fields = %w[shift_reminders swap_alerts]
      if (field = params[:field])
        raise Discourse::InvalidParameters if !fields.include?(field) || !%w[0 1].include?(params[:value])
        pref[field] = params[:value] == "1"
      else
        fields.each { |setting| pref[setting] = params[setting.to_sym] == "1" }
      end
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
    when "weekday_availability"
      raise Discourse::InvalidAccess unless @members.key?(actor) && !guests.key?(actor)
      weekday, value = params.values_at(:weekday, :value)
      period = params[:period].to_s
      period = nil if period.empty?
      raise Discourse::InvalidParameters if !Date::DAYNAMES.include?(weekday) || !%w[0 1].include?(value)
      raise Discourse::InvalidParameters if period && !PERIODS.include?(period)
      if value == "0"
        remaining = days.any? do |d|
          PERIODS.any? do |p|
            next false if d == weekday && (period.nil? || p == period)
            shift_available?(actor, d, p)
          end
        end
        raise Discourse::InvalidParameters, "Keep at least one shift selected. Use Time away to step out of the rotation." unless remaining
      end
      pref = preferences[actor] ||= preference(actor)
      avail = pref["weekday_availability"] ||= {}
      if period
        avail["#{weekday}/#{period}"] = value == "1"
      else
        avail[weekday] = value == "1"
        PERIODS.each { |p| avail["#{weekday}/#{p}"] = value == "1" }
      end
    when "preference"
      raise Discourse::InvalidAccess unless @members.key?(actor)
      field = params[:field]
      choices = {
        "preferred_day" => days.select { |roster_day| weekday_available?(actor, roster_day) },
        "preferred_period" => %w[Morning Afternoon],
        "max_shifts_per_week" => %w[1 2 3 none],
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
      previous_automatic = Hash.new { |h, k| h[k] = [] }
      (count * 7).times do |offset|
        date = first + offset
        next if !days.include?(date.strftime("%A"))
        next if sessions.key?(date.iso8601)
        PERIODS.each do |slot|
          shift_key = "#{date.iso8601}/#{slot}"
          next unless upcoming_shift?(shift_key)
          existing = sessions[shift_key]
          if existing
            next if existing["closed"]
            unless existing["advance_signup"] || existing["volunteered"]
              next unless params[:regenerate] == "1"
              existing["seats"].each do |entry|
                if entry.delete("automatic")
                  previous_automatic[shift_key] << entry["user"] if entry["user"]
                  entry["user"] = nil
                end
              end
            end
            existing.delete("advance_signup")
            existing.delete("volunteered")
            new_keys << shift_key
          else
            notes[week_start(date).iso8601] ||= ""
            new_keys << shift_key
            sessions[shift_key] = { "seats" => [{}, {}] }
          end
        end
      end
      assign_new_shifts(new_keys.select { |shift_key| sessions[shift_key]["seats"].any? { |entry| entry["user"].nil? } }, keep: previous_automatic)
      discard_invalid_swaps
      return new_keys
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
        weekday = Date.iso8601(key.split("/").first).strftime("%A")
        if assignee != shift["seats"][idx]["user"] && !weekday_available?(assignee, weekday)
          raise Discourse::InvalidParameters, "That librarian is unavailable on #{weekday}s."
        end
        raise Discourse::InvalidParameters if shift["seats"].each_with_index.any? { |s, i| i != idx && s["user"] == assignee }
        shift["seats"][idx]["user"] = assignee
      end
      shift["seats"][idx].delete("automatic")
      discard_invalid_swaps
    when "manual_schedule"
      raise Discourse::InvalidAccess unless can_manage
      day = valid_day(params[:day])
      period = params[:period].to_s
      raise Discourse::InvalidParameters if !PERIODS.include?(period)
      key = "#{day}/#{period}"
      raise Discourse::InvalidParameters unless upcoming_shift?(key) && !sessions.key?(day)
      shift = sessions[key] ||= { "seats" => [{}, {}] }
      raise Discourse::InvalidParameters, "Shift is closed." if shift["closed"]
      notes[week_start(Date.iso8601(day)).iso8601] ||= ""
      assignee = params[:user].to_s
      unless assignee.empty?
        raise Discourse::InvalidParameters unless @members.key?(assignee)
        if shift["seats"].none? { |entry| entry["user"] == assignee }
          seat = shift["seats"].find { |entry| entry["user"].nil? }
          raise Discourse::InvalidParameters, "This shift is fully staffed." unless seat
          seat.delete("automatic")
          seat["user"] = assignee
        end
      end
      discard_invalid_swaps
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

  def add_swap_notice(user_id, with_id:, gave:, took:, kind: nil)
    list = swap_notices[user_id] ||= []
    list << { "id" => SecureRandom.uuid, "with" => with_id, "gave" => gave, "took" => took, "at" => Time.now.utc.iso8601 }.tap do |notice|
      notice["kind"] = kind if kind
    end
  end

  def record_swap_patch(action, actor:, from:, offered:, to: nil, wanted: nil)
    entry = {
      "at" => Time.now.utc.iso8601,
      "action" => action,
      "actor" => actor,
      "from" => from,
      "to" => to,
      "offered" => offered,
      "wanted" => wanted,
    }.compact
    swap_history << entry
    swap_history.shift(swap_history.size - 200) if swap_history.size > 200
  end

  def link_guest(guest, account)
    raise Discourse::InvalidParameters unless members.key?(account) && !guests.key?(account)
    conflicts = sessions.filter_map do |key, shift|
      day = key.split("/").first
      next if day < @today || shift["closed"]
      users = shift["seats"].map { |seat| seat["user"] }
      if (users.include?(guest) && !eligible?(account, key)) ||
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
      %w[preferred_day preferred_period max_shifts_per_week consecutive_weekends].each do |key|
        has_guest_val = !prefs[key].nil? && !prefs[key].to_s.empty?
        has_acct_val = !account_pref[key].nil? && !account_pref[key].to_s.empty?
        account_pref[key] = prefs[key] if has_guest_val && !has_acct_val
      end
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
    @members.key?(owner) && !guests.key?(owner) && shift && !shift["closed"] && upcoming_shift?(key) &&
      shift["seats"].any? { |seat| seat["user"] == owner }
  end

  def exchange!(from, offered, to, wanted)
    raise Discourse::InvalidParameters unless swap_possible?(from, offered, to, wanted)
    [[offered, from, to], [wanted, to, from]].each do |key, owner, incoming|
      reassign_seat!(key, owner, incoming)
    end
  end

  def volunteer_exchange!(owner, key, incoming)
    raise Discourse::InvalidParameters unless volunteer_possible?(owner, key, incoming)
    reassign_seat!(key, owner, incoming)
  end

  def reassign_seat!(key, owner, incoming)
    seat = sessions[key]["seats"].find { |entry| entry["user"] == owner }
    seat.delete("automatic")
    seat["user"] = incoming
  end

  def offer_exhausted?(offer)
    eligible = @members.keys.select { |id| offer_actionable_for?(offer, id) }
    eligible.any? && eligible.all? { |id| Array(offer["rejected_by"]).include?(id) }
  end

  def discard_invalid_swaps
    offers.delete_if { |_, offer| !offerable?(offer["from"], offer["offered"]) }
    swaps.delete_if do |_, proposal|
      next true if proposal["offer_id"] && !offers.key?(proposal["offer_id"])
      if proposal["volunteer"]
        !volunteer_possible?(proposal["to"], proposal["wanted"], proposal["from"])
      else
        !swap_possible?(*proposal.values_at("from", "offered", "to", "wanted"))
      end
    end
  end

  def assign_new_shifts(keys, keep: {})
    return if keys.empty?
    load = workload
    weekly = Hash.new(0)
    daily = Hash.new(0)
    sessions.each do |key, shift|
      next if shift["closed"]
      day = Date.iso8601(key.split("/").first)
      week = week_start(day)
      shift["seats"].each do |seat|
        id = seat["user"]
        next unless id
        daily[[id, day]] += 1
        weekly[[id, week]] += 1
      end
    end

    modes = @members.keys.map { |id| preference(id)["partner_mode"] }
    paired = assign_pairs(keys, load, weekly.dup, daily.dup) if modes.any?
    plan = if modes.include?("only")
      paired
    else
      flow_plan = allocate_seats(keys, load, weekly, daily, keep: keep)
      paired ? [paired, flow_plan].min_by { |option| allocation_score(option, load, weekly, daily) } : flow_plan
    end
    plan = reduce_consecutive_weekends(plan, load, weekly, daily)
    plan.each do |key, team|
      open_seats = sessions[key]["seats"].select { |seat| seat["user"].nil? }
      open_seats.zip(team) do |seat, id|
        next unless id
        seat["user"] = id
        seat["automatic"] = true
      end
    end
  end

  def allocate_seats(keys, load, weekly, daily, keep: {})
    flow = LibraryRosterAllocator.new
    sink = flow.node
    # Each weight makes its objective dominate all lower-priority costs.
    seats = keys.size * 2
    week_weight = 8 * seats + 1
    load_weight = 2 * week_weight * (seats * (weekly.values.max.to_i + 14) + 1)
    # A repeat must cost more than any change in total workload or preferences.
    repeat_weekend = load_weight * seats * (load.values.map { |row| row[:rostered] }.max.to_i + seats + 2)
    repeat_day = repeat_weekend * (seats + 1)
    weekends = {}
    dates = {}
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
        destination = person_week
        if day.saturday? || day.sunday?
          destination = weekends[group] ||= begin
            n = flow.node
            already_booked = daily[[id, week]] + daily[[id, week + 1]]
            flow.connect(n, person_week, 1, 0) if already_booked.zero?
            flow.connect(n, person_week, seats, repeat_weekend)
            n
          end
        end
        person_day = dates[[id, day]] ||= begin
          n = flow.node
          flow.connect(n, destination, 1, 0) if daily[[id, day]].zero?
          flow.connect(n, destination, seats, repeat_day)
          n
        end
        penalty = preference_cost(id, weekday, period) * 2 - (keep[key]&.include?(id) ? 1 : 0)
        [id, flow.connect(shift, person_day, 1, penalty)]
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

  def assign_pairs(keys, load, weekly, daily)
    totals = load.transform_values { |row| row[:rostered] }
    ids = @members.keys.sort_by(&:to_i)
    candidates = keys.to_h { |key| [key, ids.select { |id| eligible?(id, key) }] }
    keys.sort_by.with_index { |key, index| [candidates[key].size, index] }.to_h do |key|
      date, period = key.split("/")
      day = Date.iso8601(date)
      week = week_start(day)
      booked = sessions[key]["seats"].filter_map { |seat| seat["user"] }
      vacancies = sessions[key]["seats"].size - booked.size
      available = candidates[key] - booked
      costs = available.to_h { |id| [id, preference_cost(id, day.strftime("%A"), period)] }
      pair = available.combination(2).lazy.select { |team| compatible_pair?(booked + team) } if vacancies >= 2
      score = lambda do |team|
        matches = team.count { |id| preference(id)["partner_mode"] == "prefer" && team.include?(preference(id)["partner_id"]) }
        over_limit = team.count { |id| (limit = max_shifts_per_week(id)) && weekly[[id, week]] >= limit }
        consecutive = team.count { |id| avoid_consecutive_weekends?(id) && weekly[[id, week]] == 0 && (weekly[[id, week - 7]] > 0 || weekly[[id, week + 7]] > 0) }
        day_repeats = team.count { |id| daily[[id, day]].positive? }
        weekend_repeats = team.count { |id| (day.saturday? || day.sunday?) && (daily[[id, week]] + daily[[id, week + 1]]).positive? }
        [day_repeats, weekend_repeats, team.sum { |id| totals[id] }, over_limit, team.sum { |id| weekly[[id, week]] }, consecutive, -matches, team.sum { |id| costs[id] }]
      end
      chosen = pair&.min_by(&score) || available.combination(1).select { |team| compatible_pair?(booked + team) }.min_by(&score) || []
      chosen.each do |id|
        totals[id] += 1
        daily[[id, day]] += 1
        weekly[[id, week]] += 1
      end
      [key, chosen]
    end
  end

  def allocation_score(plan, load, weekly, daily)
    totals = load.transform_values { |row| row[:rostered] }
    days = daily.dup
    day_repeats = weekend_repeats = 0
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
        day_repeats += 1 if days[[id, day]].positive?
        weekend_repeats += 1 if (day.saturday? || day.sunday?) && (days[[id, week]] + days[[id, week + 1]]).positive?
        days[[id, day]] += 1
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
    [day_repeats, weekend_repeats, totals.values.sum { |n| n * n }, weekly_cost, consecutive, -matches, cost]
  end

  def avoid_consecutive_weekends?(id)
    preference(id)["consecutive_weekends"] != "allow"
  end

  def reduce_consecutive_weekends(plan, load, weekly, daily)
    keys = plan.keys
    return plan if keys.size < 2
    booked = keys.to_h { |key| [key, sessions[key]["seats"].filter_map { |seat| seat["user"] }] }
    best = plan.transform_values(&:dup)
    best_score = allocation_score(best, load, weekly, daily)
    loop do
      improved = false
      keys.each_with_index do |k1, i|
        keys[(i + 1)..].each do |k2|
          t1 = best[k1]
          t2 = best[k2]
          t1.each_with_index do |u, idx1|
            t2.each_with_index do |v, idx2|
              next if u == v || t1.include?(v) || t2.include?(u) || booked[k1].include?(v) || booked[k2].include?(u)
              next unless eligible?(v, k1) && eligible?(u, k2)
              nt1 = t1.dup.tap { |t| t[idx1] = v }
              nt2 = t2.dup.tap { |t| t[idx2] = u }
              next unless compatible_pair?(booked[k1] + nt1) && compatible_pair?(booked[k2] + nt2)
              best[k1], best[k2] = nt1, nt2
              candidate_score = allocation_score(best, load, weekly, daily)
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
    pref = preference(id)
    return 1 unless pref.key?("max_shifts_per_week")
    Integer(pref["max_shifts_per_week"].to_s, exception: false)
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
