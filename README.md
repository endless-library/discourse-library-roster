# Library minding roster

A Discourse plugin for library shifts at `/library-roster`.

## Setup

Use a Discourse version with the bundled `discourse-events` plugin. Enable `discourse_events_enabled` and `discourse_post_event_enabled`. Set `library_roster_group` and `library_roster_calendar_topic_id` to the librarian group and a topic containing a `[calendar]` block. Personal events follow the calendar topic’s category permissions. Use a category restricted to the librarian group if assignments should be private.

## Architecture

- `plugin.rb` registers the routes. The controller and ERB views serve the roster.
- `lib/library_roster.rb` applies roster rules. It uses minimum-cost flow by default and considers whole pairs when librarians set partner preferences.
- `lib/library_roster_store.rb` saves roster data in Discourse PluginStore and publishes calendar replies and personal events.
- `lib/library_roster_import.rb` reads CSV files and validates past assignments before import.

## Features

- Add guests by name and link their bookings to a librarian account later.
- Preview and publish morning and afternoon shifts with two places per shift.
- Set operating days and close individual dates.
- Set shift preferences, partner preferences, unavailable dates and time away.
- Swap shifts and volunteer for open places.
- Opt in to private Discourse messages for shift reminders and available swaps.
- Publish upcoming shifts to Discourse Calendar.
- Review workloads based on rostered shifts.
- Preview and import past shifts from CSV.
