# frozen_string_literal: true

require_relative "library_roster_personal_event"
require_relative "library_roster_notifications"

module LibraryRosterStore
  KEY = "library-roster"

  def self.members
    group = Group.find_by("lower(name) = ?", SiteSetting.library_roster_group.downcase)
    return {} unless group
    group.users.real.where(active: true).where("suspended_till IS NULL OR suspended_till <= ?", Time.current)
      .pluck(:id, :username).to_h.transform_keys(&:to_s)
  end

  def self.read(members)
    state = (PluginStore.get(KEY, "state") || {}).to_hash
    zone = Time.find_zone!(SiteSetting.library_roster_timezone)
    now = zone.now
    started = ->(key) { LibraryRosterPersonalEvent.starts_at(key, zone) <= now }
    [state, LibraryRoster.new(state, members, now.to_date.iso8601, shift_started: started)]
  end

  def self.with_locked_roster
    ActiveRecord::Base.transaction do
      DB.query_single("SELECT pg_advisory_xact_lock(748291024)")
      users = members
      state, roster = read(users)
      yield state, roster, users
    end
  end

  def self.update(reconcile_calendar: false)
    upcoming = {}
    new_offers = []
    new_swaps = []
    exhausted_offers = []
    users_snapshot = nil
    roster_snapshot = nil

    with_locked_roster do |state, roster, users|
      existing_offers = roster.offers.keys
      existing_swaps = roster.swaps.keys
      existing_exhausted = roster.offers.select { |_, offer| offer["exhausted_notified"] }.keys
      before = roster.sessions.transform_values { |session| calendar_assignment(session) } unless reconcile_calendar
      yield roster, users
      upcoming = roster.sessions.select do |key, session|
        (reconcile_calendar || before[key] != calendar_assignment(session)) && roster.upcoming_shift?(key)
      end.transform_values { |session| session.deep_dup }
      new_offers = roster.offers.keys - existing_offers
      new_swaps = roster.swaps.keys - existing_swaps
      exhausted_offers = roster.offers.select { |id, offer| offer["exhausted_notified"] && !existing_exhausted.include?(id) }.keys
      users_snapshot = users
      roster_snapshot = roster
      PluginStore.set(KEY, "state", state)
    end

    return if upcoming.empty? && new_offers.empty? && new_swaps.empty? && exhausted_offers.empty?

    calendar = Topic.find(SiteSetting.library_roster_calendar_topic_id)
    new_post_ids = {}
    new_event_post_ids = {}

    upcoming.each do |key, session|
      day, period = key.split("/")
      names = session["seats"].map do |seat|
        id = seat["user"]
        next roster_snapshot.guests.fetch(id) if roster_snapshot.guests.key?(id)
        username = users_snapshot[id] || (id && User.where(id: id).pick(:username))
        username || "Coverage needed"
      end
      label = session["closed"] ? "Library closed" : names.join(" and ")
      title = ["Library minding", period, label].compact.join(" · ")
      raw = "#{title}\n\n[date=#{day} timezone=\"#{SiteSetting.library_roster_timezone}\"]"
      post = Post.find_by(id: session["post"])
      if post
        post.revise(Discourse.system_user, { raw: raw }, bypass_bump: true) if post.raw != raw
      else
        post = PostCreator.create!(Discourse.system_user, topic_id: calendar.id, raw: raw, skip_validations: true, no_bump: true)
        session["post"] = post.id
        new_post_ids[key] = post.id
      end
      before_event_post = session["event_post"]
      LibraryRosterPersonalEvent.sync!(session, day, period, calendar, users_snapshot)
      new_event_post_ids[key] = session["event_post"] if session["event_post"] != before_event_post
    end

    if new_post_ids.any? || new_event_post_ids.any?
      with_locked_roster do |state, roster, _users|
        new_post_ids.each { |key, post_id| roster.sessions[key]["post"] = post_id if roster.sessions[key] }
        new_event_post_ids.each { |key, event_post_id| roster.sessions[key]["event_post"] = event_post_id if roster.sessions[key] }
        PluginStore.set(KEY, "state", state)
      end
    end

    notifications = LibraryRosterNotifications.new(roster_snapshot, calendar)
    new_offers.each { |id| notifications.send_swap(id) }
    new_swaps.each { |id| notifications.send_swap_request(id) }
    exhausted_offers.each { |id| notifications.send_offer_exhausted(id) }
  end

  def self.calendar_assignment(session)
    [session["closed"], session["seats"].map { |seat| seat["user"] }]
  end
  private_class_method :calendar_assignment
end
