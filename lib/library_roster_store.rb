# frozen_string_literal: true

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
    [state, LibraryRoster.new(state, members, zone.today.iso8601)]
  end

  def self.update
    ActiveRecord::Base.transaction do
      DB.query_single("SELECT pg_advisory_xact_lock(748291024)")
      users = members
      state, roster = read(users)
      yield roster, users
      today = Time.find_zone!(SiteSetting.library_roster_timezone).today.iso8601
      roster.sessions.each do |key, session|
        day, period = key.split("/")
        next if day < today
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
          topic = Topic.find(SiteSetting.library_roster_calendar_topic_id)
          post = PostCreator.create!(Discourse.system_user, topic_id: topic.id, raw: raw, skip_validations: true)
          session["post"] = post.id
        end
      end
      PluginStore.set(KEY, "state", state)
    end
  end
end
