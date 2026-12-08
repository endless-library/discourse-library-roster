# frozen_string_literal: true

# Keep the event topic stable when a swap changes its invitees.
module LibraryRosterPersonalEvent
  CUSTOM_FIELD = "library_roster_personal_event"

  module FinderExtension
    def search(user, params = {})
      events = super
      return events if params[:attending_user].present? || params["attending_user"].present?

      if user
        going = DiscourseEvents::Events::Invitee.statuses[:going]
        events.where(
          "NOT EXISTS (" \
            "SELECT 1 FROM post_custom_fields pcf " \
            "WHERE pcf.post_id = discourse_post_event_events.id " \
            "AND pcf.name = :field" \
          ") OR EXISTS (" \
            "SELECT 1 FROM discourse_post_event_invitees dpei " \
            "WHERE dpei.post_id = discourse_post_event_events.id " \
            "AND dpei.user_id = :user_id " \
            "AND dpei.status = :going" \
          ")",
          field: CUSTOM_FIELD,
          user_id: user.id,
          going: going,
        )
      else
        events.where(
          "NOT EXISTS (" \
            "SELECT 1 FROM post_custom_fields pcf " \
            "WHERE pcf.post_id = discourse_post_event_events.id " \
            "AND pcf.name = :field" \
          ")",
          field: CUSTOM_FIELD,
        )
      end
    end
  end

  def self.sync!(session, day, period, calendar, members)
    assigned = session["seats"].filter_map { |seat| seat["user"] if members.key?(seat["user"]) }
    assigned = [] if session["closed"]
    post = Post.find_by(id: session["event_post"]) if session["event_post"]
    return if assigned.empty? && !post

    unless defined?(DiscourseEvents::Events::Event) && SiteSetting.discourse_events_enabled && SiteSetting.discourse_post_event_enabled
      raise Discourse::InvalidParameters, "Enable Discourse Events and post events before scheduling."
    end
    if calendar.private_message? || !calendar.category_id
      raise Discourse::InvalidParameters, "Choose a calendar topic in a category readable by the librarians."
    end
    if post && post.topic.category_id != calendar.category_id
      raise Discourse::InvalidParameters, "The shift event and roster calendar must share a category."
    end

    title = ["Library minding", day, period].compact.join(" · ")
    raw = if assigned.empty?
      session["closed"] ? "Library closed." : "See the library roster for current assignments."
    else
      names = session["seats"].filter_map do |seat|
        uid = seat["user"]
        next unless uid
        member_name = members[uid]
        member_name if member_name
      end
      note = names.any? ? "\n\nOn shift: #{names.join(" and ")}" : ""
      "#{event_markup(day, period)}#{note}"
    end
    if post
      post.topic.update_columns(visible: true) unless post.topic.visible?
      post.revise(Discourse.system_user, { raw: raw }, bypass_bump: true) unless post.raw == raw
    else
      post = PostCreator.create!(Discourse.system_user, category: calendar.category_id, title: title,
                                                        raw: raw, skip_validations: true, no_bump: true)
      session["event_post"] = post.id
    end
    mark_personal_event!(post)

    event = DiscourseEvents::Events::Event.find_by(id: post.id)
    if assigned.empty?
      event&.destroy!
      return
    end
    raise Discourse::InvalidParameters, "The roster event could not be created." unless event
    sync_invitees!(event, assigned.map(&:to_i))
  end

  def self.mark_personal_event!(post)
    return if post.custom_fields[CUSTOM_FIELD] == "true"

    post.custom_fields[CUSTOM_FIELD] = "true"
    post.save_custom_fields
  end

  def self.repair_existing!
    state = PluginStore.get(LibraryRosterStore::KEY, "state")
    return unless state.is_a?(Hash)

    sessions = state["sessions"]
    return unless sessions.is_a?(Hash)

    post_ids = sessions.values.filter_map { |session| session["event_post"] }.uniq
    return if post_ids.empty?

    posts = Post.where(id: post_ids).pluck(:id, :topic_id)
    return if posts.empty?

    existing_post_ids = posts.map(&:first)
    topic_ids = posts.map(&:last).uniq

    Topic.where(id: topic_ids, visible: false).update_all(visible: true)

    tagged_ids = PostCustomField.where(post_id: existing_post_ids, name: CUSTOM_FIELD).pluck(:post_id)
    (existing_post_ids - tagged_ids).each do |post_id|
      PostCustomField.find_or_create_by!(post_id: post_id, name: CUSTOM_FIELD) do |field|
        field.value = "true"
      end
    end
  end

  def self.sync_invitees!(event, assigned)
    event.invitees.where.not(user_id: assigned).destroy_all
    going = DiscourseEvents::Events::Invitee.statuses[:going]
    assigned.each do |id|
      invitee = event.invitees.find_by(user_id: id)
      if !invitee
        DiscourseEvents::Events::Invitee.create_attendance!(id, event.id, :going)
      elsif invitee.status != going
        invitee.update_attendance!(:going)
      end
    end
  end

  def self.starts_at(key, zone)
    day, period = key.split("/")
    first, = hours(period)
    zone.parse("#{day} #{first}")
  end

  def self.hours(period)
    morning = SiteSetting.library_roster_morning_hours
    afternoon = SiteSetting.library_roster_afternoon_hours
    spans = { "Morning" => morning, "Afternoon" => afternoon }
    hours = spans.fetch(period) { "#{morning.split('-').first}-#{afternoon.split('-').last}" }
    first, last = hours.split("-", 2)
    clock = /\A(?:[01]\d|2[0-3]):[0-5]\d\z/
    unless first&.match?(clock) && last&.match?(clock) && first < last
      raise Discourse::InvalidParameters, "Set roster hours as HH:MM-HH:MM, with the finish after the start."
    end
    [first, last]
  end

  def self.event_markup(day, period)
    first, last = hours(period)
    zone = SiteSetting.library_roster_timezone
    name = ["Library minding", period].compact.join(" · ")
    %([event start="#{day} #{first}" end="#{day} #{last}" timezone="#{zone}" name="#{name}" status="standalone"]\n[/event])
  end
end
