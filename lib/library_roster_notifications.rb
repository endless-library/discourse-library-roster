# frozen_string_literal: true

class LibraryRosterNotifications
  def initialize(roster, calendar)
    @roster = roster
    @calendar = calendar
    @zone = Time.find_zone!(SiteSetting.library_roster_timezone)
    @now = @zone.now
  end

  def send_swap(offer_id)
    return unless @roster.preferences.any? { |_, pref| pref["swap_alerts"] == true }
    offer = @roster.offers.fetch(offer_id)
    today = @now.to_date.iso8601
    future = @roster.sessions.keys.select do |key|
      day = key.split("/").first
      day > today || (day == today && starts_at(key) > @now)
    end
    key = offer.fetch("offered")
    @roster.swap_alert_recipients(offer, future).each do |id|
      deliver(id, "library_roster_swap", key, "swap-#{offer_id}")
    end
  end

  def send_swap_request(swap_id)
    swap = @roster.swaps.fetch(swap_id)
    wanted = swap.fetch("wanted")
    requester = @roster.members[swap["from"]] || User.where(id: swap["from"]).pick(:username) || "A librarian"
    if swap["volunteer"]
      deliver(
        swap["to"],
        "library_roster_volunteer_request",
        wanted,
        "swap-#{swap_id}",
        requester: requester,
      )
    else
      deliver(
        swap["to"],
        "library_roster_swap_request",
        wanted,
        "swap-#{swap_id}",
        requester: requester,
        offered: format_shift(starts_at(swap.fetch("offered"))),
      )
    end
  end

  def send_offer_exhausted(offer_id)
    offer = @roster.offers.fetch(offer_id)
    deliver(offer["from"], "library_roster_swap_exhausted", offer.fetch("offered"), "swap-#{offer_id}")
  end

  def send_reminders
    changed = false
    deadline = @now + 24.hours
    days = @now.to_date.iso8601..deadline.to_date.iso8601
    @roster.sessions.each do |key, shift|
      next unless days.cover?(key.split("/").first)
      recipients = @roster.reminder_recipients(key)
      next if recipients.empty?
      start = starts_at(key)
      next if @now >= start || start > deadline
      recipients.each do |id|
        next unless deliver(id, "library_roster_reminder", key, "my-next-shift")
        (shift["reminded"] ||= []) << id
        changed = true
      end
    end
    changed
  end

  private

  def starts_at(key)
    LibraryRosterPersonalEvent.starts_at(key, @zone)
  end

  def format_shift(time)
    time.strftime("%A %-d %B, %-I:%M %p %Z")
  end

  def deliver(id, type, key, anchor, **extra)
    return if @roster.guests.key?(id)
    user = User.find_by(id: id)
    return unless user && Guardian.new(user).can_see?(@calendar)
    SystemMessage.create_from_system_user(
      user, type,
      shift: format_shift(starts_at(key)),
      roster_url: "#{Discourse.base_url}/library-roster##{anchor}",
      **extra,
    )
  end
end
