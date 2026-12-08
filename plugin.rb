# frozen_string_literal: true
# name: discourse-library-roster
# about: Assign library minding sessions and publish them to a Discourse calendar.
# version: 0.1.0
# authors: Endless Library

register_asset "stylesheets/library-roster.scss"

after_initialize do
  require_relative "lib/library_roster"
  require_relative "lib/library_roster_import"
  require_relative "lib/library_roster_store"
  require_relative "app/controllers/library_roster_controller"
  require_relative "jobs/scheduled/library_roster_shift_reminders"
  require_relative "jobs/onceoff/repair_library_roster_personal_events"

  register_post_custom_field_type(LibraryRosterPersonalEvent::CUSTOM_FIELD, :string)

  reloadable_patch do
    if defined?(DiscourseEvents::Events::Finder)
      DiscourseEvents::Events::Finder.singleton_class.prepend(
        LibraryRosterPersonalEvent::FinderExtension,
      )
    end
  end

  Discourse::Application.routes.append do
    get "/library-roster/export.csv" => "library_roster#export"
    post "/library-roster/history" => "library_roster#history"
    get "/library-roster" => "library_roster#index"
    post "/library-roster" => "library_roster#update"
  end
end
