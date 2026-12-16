# Library minding roster

A Discourse plugin for library shifts at `/library-roster`.

## Setup

Use a Discourse version with the bundled `discourse-events` plugin. Enable `discourse_events_enabled` and `discourse_post_event_enabled`. Set `library_roster_group` and `library_roster_calendar_topic_id` to the librarian group and a topic containing a `[calendar]` block. Optionally set `library_roster_manager_groups` to grant roster management access without full admin permissions. Personal events follow the calendar topic’s category permissions. Use a category restricted to the librarian group if assignments should be private.

## Architecture

- `plugin.rb` registers the routes. The controller and ERB views serve the roster.
- `lib/library_roster.rb` applies roster rules. It uses minimum-cost flow by default and considers whole pairs when librarians set partner preferences.
- `lib/library_roster_store.rb` saves roster data in Discourse PluginStore and publishes calendar replies and personal events.
- `lib/library_roster_import.rb` reads CSV files and validates past assignments before import.

## Features

- Add guests by name and link their bookings to a librarian account later.
- Preview, regenerate, and publish morning and afternoon shifts with two places per shift, or manually schedule and edit individual assignments.
- Set operating days and close individual dates.
- Set usual per-shift availability, shift preferences, partner preferences, unavailable dates, availability review dates, and time away.
- Propose direct swaps, post open swap offers, volunteer for open places, and take an offered shift without a swap.
- Opt in to private Discourse messages for shift reminders and available swaps; swap requests also message the librarian who needs to confirm.
- Publish upcoming shifts to Discourse Calendar.
- Review workloads (including % of shifts since first shift) and check who is unavailable or still to review availability.
- Import past shifts from CSV and export the roster as CSV.

## Local preview

Run `ruby bin/preview` to start a standalone ERB preview server at `http://127.0.0.1:4567/library-roster` without a Discourse instance.
