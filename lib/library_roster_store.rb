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
    with_locked_roster do |state, roster, users|
      existing_offers = roster.offers.keys
      before = roster.sessions.transform_values { |session| calendar_assignment(session) } unless reconcile_calendar
      yield roster, users
      upcoming = roster.sessions.select do |key, session|
        (reconcile_calendar || before[key] != calendar_assignment(session)) && roster.upcoming_shift?(key)
      end
      new_offers = roster.offers.keys - existing_offers
      calendar = Topic.find(SiteSetting.library_roster_calendar_topic_id) if upcoming.any? || new_offers.any?
      upcoming.each do |key, session|
        day, period = key.split("/")
        names = session["seats"].map do |seat|
          id = seat["user"]
          next roster.guests.fetch(id) if roster.guests.key?(id)
          username = users[id] || (id && User.where(id: id).pick(:username))
          username ? "@#{username}" : "Coverage needed"
        end
        label = session["closed"] ? "Library closed" : names.join(" and ")
        title = ["Library minding", period, label].compact.join(" · ")
        raw = "#{title}\n\n[date=#{day} timezone=\"#{SiteSetting.library_roster_timezone}\"]"
        post = Post.find_by(id: session["post"])
        if post
          post.revise(Discourse.system_user, { raw: raw }) if post.raw != raw
        else
          post = PostCreator.create!(Discourse.system_user, topic_id: calendar.id, raw: raw, skip_validations: true)
          session["post"] = post.id
        end
        LibraryRosterPersonalEvent.sync!(session, day, period, calendar, users)
      end
      new_offers.each do |id|
        LibraryRosterNotifications.new(roster, calendar).send_swap(id)
      end
      PluginStore.set(KEY, "state", state)
    end
  end

  def self.calendar_assignment(session)
    [session["closed"], session["seats"].map { |seat| seat["user"] }]
  end
  private_class_method :calendar_assignment
end
