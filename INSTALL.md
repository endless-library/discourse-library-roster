# Installing `discourse-library-roster`

## Official Documentation

Before following the plugin-specific steps below, refer to the official Discourse documentation for installing plugins on a self-hosted Docker instance:

- [Install plugins on a self-hosted site (Discourse Meta)](https://meta.discourse.org/t/install-plugins-on-a-self-hosted-site/19157)
- [Discourse Calendar (and Event) plugin documentation](https://meta.discourse.org/t/discourse-calendar-and-event/97376)

## Prerequisites

- A self-hosted Discourse instance running a version with the bundled `discourse-events` / calendar support.
- SSH access to the Discourse host with permission to edit `/var/discourse/containers/app.yml` and run `./launcher`.
- If this repository is private, a GitHub deploy key or fine-grained Personal Access Token (PAT) configured on the host.

## Installation Steps

1. **Edit your container configuration** on the Discourse host:
   ```bash
   cd /var/discourse
   nano containers/app.yml
   ```

2. **Add the plugin repository** under `hooks: after_code:`:
   ```yaml
   hooks:
     after_code:
       - exec:
           cd: $home/plugins
           cmd:
             - git clone https://github.com/endless-library/discourse-library-roster.git
   ```
   *(Replace with an SSH URL or PAT-authenticated HTTPS URL if the repository is private.)*

3. **Rebuild the Discourse container** (expect ~3–5 minutes of downtime on a single-container setup):
   ```bash
   cd /var/discourse
   ./launcher rebuild app
   ```
   This plugin uses Discourse's built-in `PluginStore` and adds no database migrations or extra Ruby gems.

## Post-Install Configuration

You can apply these settings in the Discourse Admin UI (**Admin → Settings → Plugins**) or automate them with `rails runner` / the Discourse Admin API:

1. **Enable Discourse Events / Calendar settings**:
   - `discourse_events_enabled`: `true`
   - `discourse_post_event_enabled`: `true`

2. **Create the librarian group**:
   - Create a group (default name: `librarians`) and add the users who should access the roster.

3. **Create the calendar topic**:
   - Create a category (restrict its permissions to the librarian group if shift assignments should be private; personal events inherit this category's permissions).
   - Create a topic in that category containing a `[calendar]` block and note its numeric topic ID from the URL.

4. **Configure `discourse-library-roster` settings**:
   - `library_roster_group`: name of your librarian group (default: `librarians`)
   - `library_roster_calendar_topic_id`: numeric ID of the `[calendar]` topic
   - `library_roster_timezone`: IANA timezone (default: `Australia/Sydney`)
   - `library_roster_morning_hours`: morning shift window (default: `10:00-14:00`)
   - `library_roster_afternoon_hours`: afternoon shift window (default: `14:00-18:00`)

5. **Verify**:
   - Sign in as a member of the librarian group and visit `https://<your-discourse>/library-roster`.
   - Optionally import past shifts from CSV via `/library-roster/history`.
