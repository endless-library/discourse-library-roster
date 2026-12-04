# frozen_string_literal: true

module Jobs
  class LibraryRosterShiftReminders < ::Jobs::Scheduled
    every 15.minutes

    def execute(_args)
      calendar = Topic.find_by(id: SiteSetting.library_roster_calendar_topic_id)
      return unless calendar
      LibraryRosterStore.with_locked_roster do |state, roster, _users|
        if LibraryRosterNotifications.new(roster, calendar).send_reminders
          PluginStore.set(LibraryRosterStore::KEY, "state", state)
        end
      end
    end
  end
end
