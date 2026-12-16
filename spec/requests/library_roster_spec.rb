# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Library roster" do
  fab!(:librarians, :group)
  fab!(:librarian, :user)
  fab!(:admin)
  fab!(:calendar) { Fabricate(:post, raw: "[calendar]\n[/calendar]") }

  before do
    SiteSetting.discourse_events_enabled = true
    SiteSetting.discourse_post_event_enabled = true
    SiteSetting.library_roster_group = librarians.name
    SiteSetting.library_roster_calendar_topic_id = calendar.topic_id
    librarians.add(librarian)
  end

  let(:saturday) { Time.find_zone!("Australia/Sydney").today.next_occurring(:saturday).iso8601 }

  def preview_schedule
    post "/library-roster", params: { operation: "schedule", day: saturday, weeks: 1 }
    expect(response).to have_http_status(:ok)
    Nokogiri::HTML5(response.body).at_css('input[name="preview_token"]')&.[]("value")
  end

  def publish_schedule(token = preview_schedule)
    expect(token).to be_present
    post "/library-roster", params: {
      operation: "schedule", day: saturday, weeks: 1, preview_token: token,
    }
  end

  it "shows shift unavailability only to roster managers" do
    sign_in(admin)
    publish_schedule
    sign_in(librarian)
    post "/library-roster", params: { operation: "block", day: saturday, period: "Morning" }
    get "/library-roster", params: { view: "manage", tool: "unavailable", fragment: "1" }
    expect(response.body).not_to include('id="shift-unavailability"')
    sign_in(admin)
    get "/library-roster", params: { view: "manage", tool: "unavailable", fragment: "1" }
    report = Nokogiri::HTML5(response.body).at_css("#shift-unavailability")
    expect(report.css("tbody tr").map(&:text).join).to include("Morning", librarian.username)
    expect(report.css("tbody tr").map(&:text).join).not_to include("Afternoon")
  end

  it "publishes only after a manager reviews the current assignments" do
    sign_in(admin)
    token = preview_schedule
    expect(response.body).to include("Proposed shifts", librarian.username, "Availability still to check")
    expect(LibraryRosterStore.read(LibraryRosterStore.members).last.sessions).to be_empty

    post "/library-roster", params: { operation: "close_day", day: saturday }
    publish_schedule(token)
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("The roster changed")
    expect(LibraryRosterStore.read(LibraryRosterStore.members).last.sessions.size).to eq(2)

    replacement = Nokogiri::HTML5(response.body).at_css('input[name="preview_token"]')["value"]
    publish_schedule(replacement)
    expect(response).to have_http_status(:see_other)
    expect(LibraryRosterStore.read(LibraryRosterStore.members).last.sessions.size).to eq(4)
  end

  it "warns about incomplete availability reviews and can publish even if the warning changes" do
    sign_in(librarian)
    post "/library-roster", params: { operation: "review_dates", through: saturday }
    expect(response).to have_http_status(:see_other)

    sign_in(admin)
    token = preview_schedule
    warning = Nokogiri::HTML5(response.body).at_css(".el-roster__review-warning")
    expect(warning.at_css("li").text).to include(librarian.username, "Reviewed through")

    sign_in(librarian)
    post "/library-roster", params: { operation: "review_dates", through: (Date.iso8601(saturday) + 1).iso8601 }
    expect(response).to have_http_status(:see_other)

    sign_in(admin)
    publish_schedule(token)
    expect(response).to have_http_status(:see_other)
  end

  it "renders the roster, persists assignments and revises the same calendar reply on closure" do
    sign_in(admin)
    get "/library-roster.json"
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["html"]).to include("Library roster")
    get "/library-roster"
    expect(response).to have_http_status(:ok)

    publish_schedule
    expect(response).to have_http_status(:see_other)
    sessions = LibraryRosterStore.read(LibraryRosterStore.members).last.sessions
    expect(sessions.size).to eq(4)
    morning = Post.find(sessions.fetch("#{saturday}/Morning").fetch("post"))
    expect(morning.topic_id).to eq(calendar.topic_id)
    expect(morning.raw).to include(librarian.username, "[date=#{saturday}")
    expect {
      post "/library-roster", params: { operation: "close_day", day: saturday }
    }.not_to change { calendar.topic.posts.count }
    expect(response).to have_http_status(:see_other)
    expect(morning.reload.raw).to include("Library closed")
  end

  it "saves availability without resyncing calendar events" do
    sign_in(admin)
    publish_schedule
    expect(response).to have_http_status(:see_other)

    sign_in(librarian)
    allow(LibraryRosterPersonalEvent).to receive(:sync!).and_call_original
    post "/library-roster", params: { operation: "review_dates", through: saturday }

    expect(response).to have_http_status(:see_other)
    roster = LibraryRosterStore.read(LibraryRosterStore.members).last
    expect(roster.preference(librarian.id.to_s)["through"]).to eq(saturday)
    expect(LibraryRosterPersonalEvent).not_to have_received(:sync!)
  end

  it "saves a librarian’s pairing and rejects self-pairing or someone outside the group" do
    partner = Fabricate(:user)
    librarians.add(partner)
    sign_in(librarian)
    post "/library-roster", params: { operation: "partner_preference", partner_mode: "only", partner_id: partner.id }
    expect(response).to have_http_status(:see_other)
    get "/library-roster", params: { panel: "preferences", fragment: "1" }
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Only with #{partner.username}")
    [librarian, admin].each do |invalid|
      post "/library-roster", params: { operation: "partner_preference", partner_mode: "prefer", partner_id: invalid.id }
      expect(response).to have_http_status(:bad_request)
    end
    expect(LibraryRosterStore.read(LibraryRosterStore.members).last.preference(librarian.id.to_s)["partner_id"]).to eq(partner.id.to_s)
  end

  it "lets managers roster a guest by name and invite only real accounts to the shift event" do
    sign_in(librarian)
    post "/library-roster", params: { operation: "add_guest", name: "River" }
    expect(response).to have_http_status(:forbidden)
    sign_in(admin)
    post "/library-roster", params: { operation: "add_guest", name: "River" }
    expect(response).to have_http_status(:see_other)
    get "/library-roster", params: { panel: "guests", fragment: "1" }
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("River")
    publish_schedule
    roster = LibraryRosterStore.read(LibraryRosterStore.members).last
    shift = roster.sessions.fetch("#{saturday}/Morning")
    post_text = Post.find(shift.fetch("post")).raw
    expect(post_text).to include("River")
    expect(post_text).not_to include("@River")
    event = DiscourseEvents::Events::Event.find(shift.fetch("event_post"))
    expect(event.invitees.pluck(:user_id)).to contain_exactly(librarian.id)
    newcomer = Fabricate(:user)
    librarians.add(newcomer)
    post "/library-roster", params: { operation: "link_guest", guest: roster.guests.key("River"), account: newcomer.id }
    expect(response).to have_http_status(:see_other)
    expect(event.invitees.pluck(:user_id)).to contain_exactly(librarian.id, newcomer.id)
  end

  def roster_messages(user, subject)
    Topic.where(archetype: Archetype.private_message, user_id: Discourse.system_user.id)
      .joins(:topic_allowed_users)
      .where(topic_allowed_users: { user_id: user.id })
      .where("topics.title LIKE ?", "#{subject}%")
  end

  it "sends a private reminder once, within 24 hours of the configured local start" do
    zone = Time.find_zone!("Australia/Sydney")
    start = zone.parse("#{saturday} 10:00")
    sign_in(admin)
    publish_schedule
    expect(response).to have_http_status(:see_other)
    reminders = roster_messages(librarian, "Your library shift")
    freeze_time((start - 24.hours).to_time) { Jobs::LibraryRosterShiftReminders.new.execute({}) }
    expect(reminders).to be_empty

    sign_in(librarian)
    post "/library-roster", params: { operation: "notification_preferences", shift_reminders: "1" }
    expect(response).to have_http_status(:see_other)
    freeze_time((start - 24.hours - 1.minute).to_time) { Jobs::LibraryRosterShiftReminders.new.execute({}) }
    expect(reminders.count).to eq(0)
    freeze_time((start - 24.hours).to_time) do
      2.times { Jobs::LibraryRosterShiftReminders.new.execute({}) }
    end
    expect(reminders.count).to eq(1)
    expect(reminders.first.first_post.raw).to include("10:00 AM", "/library-roster#my-next-shift")
    sign_in(librarian)
    post "/library-roster", params: { operation: "notification_preferences" }
    freeze_time((start - 1.hour).to_time) { Jobs::LibraryRosterShiftReminders.new.execute({}) }
    expect(reminders.count).to eq(1)
  end

  it "messages only available swap subscribers and links to the actionable offer" do
    3.times { librarians.add(Fabricate(:user)) }
    sign_in(admin)
    publish_schedule
    roster = LibraryRosterStore.read(LibraryRosterStore.members).last
    offered = "#{saturday}/Morning"
    from = User.find(roster.sessions.fetch(offered)["seats"].first.fetch("user"))
    claimant, blocked = roster.sessions.fetch("#{saturday}/Afternoon")["seats"].map { |seat| User.find(seat.fetch("user")) }
    [claimant, blocked].each do |user|
      sign_in(user)
      post "/library-roster", params: { operation: "notification_preferences", swap_alerts: "1" }
      expect(response).to have_http_status(:see_other)
    end
    post "/library-roster", params: { operation: "block", day: saturday, period: "Morning" }
    sign_in(from)
    2.times { post "/library-roster", params: { operation: "offer_swap", offered: offered } }
    expect(response).to have_http_status(:see_other)
    offers = LibraryRosterStore.read(LibraryRosterStore.members).last.offers
    expect(roster_messages(claimant, "Library shift swap").count).to eq(1)
    expect(roster_messages(claimant, "Library shift swap").first.first_post.raw).to include(
      "/library-roster#swap-#{offers.keys.fetch(0)}",
      "volunteer to cover",
    )
    expect(roster_messages(blocked, "Library shift swap")).to be_empty
  end

  it "keeps shift invitations scoped to the assigned librarians" do
    2.times { librarians.add(Fabricate(:user)) }
    sign_in(admin)
    publish_schedule
    expect(response).to have_http_status(:see_other)

    shift = LibraryRosterStore.read(LibraryRosterStore.members).last.sessions.fetch("#{saturday}/Morning")
    event = DiscourseEvents::Events::Event.find(shift.fetch("event_post"))
    assigned_ids = shift.fetch("seats").filter_map { |seat| seat["user"]&.to_i }
    expect(event.invitees.pluck(:user_id)).to match_array(assigned_ids)
    expect(event.raw_invitees).to be_empty
    expect(event).to be_standalone
    expect(Notification.where(topic_id: event.post.topic_id, notification_type: Notification.types[:event_invitation])
      .where.not(user_id: assigned_ids)).to be_empty
  end

  it "keeps started vacancies closed to volunteers while later shifts can be claimed" do
    day = saturday
    sign_in(admin)
    post "/library-roster", params: { operation: "close_day", day: day }
    post "/library-roster", params: { operation: "reopen_day", day: day }
    sign_in(librarian)

    freeze_time(Time.find_zone!("Australia/Sydney").parse("#{day} 11:00").to_time) do
      post "/library-roster", params: { operation: "cover", shift: "#{day}/Morning" }
      expect(response).to have_http_status(:bad_request)

      post "/library-roster", params: { operation: "cover", shift: "#{day}/Afternoon" }
      expect(response).to have_http_status(:see_other)
    end

    sessions = LibraryRosterStore.read(LibraryRosterStore.members).last.sessions
    expect(sessions.fetch("#{day}/Morning")["seats"].filter_map { |seat| seat["user"] }).to be_empty
    expect(sessions.fetch("#{day}/Afternoon")["seats"].filter_map { |seat| seat["user"] }).to eq([librarian.id.to_s])
  end

  def personal_event_ids(user)
    sign_in(user)
    get "/discourse-post-event/events.json", params: { attending_user: user.username }
    expect(response).to have_http_status(:ok)
    result = response.parsed_body
    (result.is_a?(Array) ? result : result.fetch("events")).pluck("id")
  end

  def upcoming_event_ids(user)
    sign_in(user)
    get "/discourse-post-event/events.json"
    expect(response).to have_http_status(:ok)
    result = response.parsed_body
    (result.is_a?(Array) ? result : result.fetch("events")).pluck("id")
  end

  it "shows each user only their own roster shifts in upcoming events alongside regular events" do
    second = Fabricate(:user)
    unassigned = Fabricate(:user)
    librarians.add(second)
    librarians.add(unassigned)

    community = PostCreator.create!(
      Discourse.system_user,
      category: calendar.topic.category_id,
      title: "Community book club",
      raw: %([event start="#{saturday} 18:30" end="#{saturday} 20:00" timezone="Australia/Sydney" name="Book club" status="public"]\n[/event]),
      skip_validations: true,
    )

    sign_in(admin)
    post "/library-roster", params: { operation: "manual_schedule", day: saturday, period: "Morning", user: librarian.id.to_s }
    post "/library-roster", params: { operation: "manual_schedule", day: saturday, period: "Afternoon", user: second.id.to_s }
    expect(response).to have_http_status(:see_other)

    roster = LibraryRosterStore.read(LibraryRosterStore.members).last
    am_id = roster.sessions.fetch("#{saturday}/Morning").fetch("event_post")
    pm_id = roster.sessions.fetch("#{saturday}/Afternoon").fetch("event_post")

    expect(upcoming_event_ids(librarian)).to include(community.id, am_id)
    expect(upcoming_event_ids(librarian)).not_to include(pm_id)
    expect(upcoming_event_ids(second)).to include(community.id, pm_id)
    expect(upcoming_event_ids(second)).not_to include(am_id)
    expect(upcoming_event_ids(unassigned)).to include(community.id)
    expect(upcoming_event_ids(unassigned)).not_to include(am_id, pm_id)
    expect(upcoming_event_ids(admin)).to include(community.id)
    expect(upcoming_event_ids(admin)).not_to include(am_id, pm_id)
    anon_ids = DiscourseEvents::Events::Finder.search(nil).map(&:id)
    expect(anon_ids).to include(community.id)
    expect(anon_ids).not_to include(am_id, pm_id)
  end

  it "repairs legacy unlisted and untagged shift event topics" do
    second = Fabricate(:user)
    librarians.add(second)

    sign_in(admin)
    post "/library-roster", params: { operation: "manual_schedule", day: saturday, period: "Morning", user: librarian.id.to_s }
    post "/library-roster", params: { operation: "manual_schedule", day: saturday, period: "Afternoon", user: second.id.to_s }
    expect(response).to have_http_status(:see_other)

    roster = LibraryRosterStore.read(LibraryRosterStore.members).last
    am_id = roster.sessions.fetch("#{saturday}/Morning").fetch("event_post")
    pm_id = roster.sessions.fetch("#{saturday}/Afternoon").fetch("event_post")
    am_post = Post.find(am_id)
    am_post.topic.update_columns(visible: false)
    PostCustomField.where(post_id: am_id, name: LibraryRosterPersonalEvent::CUSTOM_FIELD).delete_all

    expect(upcoming_event_ids(librarian)).not_to include(am_id)

    Jobs::RepairLibraryRosterPersonalEvents.new.execute_onceoff({})

    expect(am_post.topic.reload.visible).to eq(true)
    expect(upcoming_event_ids(librarian)).to include(am_id)
    expect(upcoming_event_ids(librarian)).not_to include(pm_id)
    expect(upcoming_event_ids(second)).to include(pm_id)
    expect(upcoming_event_ids(second)).not_to include(am_id)
  end

  it "moves the two events between personal calendars on a swap and removes closed shifts" do
    3.times { librarians.add(Fabricate(:user)) }
    sign_in(admin)
    publish_schedule
    expect(response).to have_http_status(:see_other)
    roster = LibraryRosterStore.read(LibraryRosterStore.members).last
    morning_key = "#{saturday}/Morning"
    afternoon_key = "#{saturday}/Afternoon"
    morning, afternoon = roster.sessions.values_at(morning_key, afternoon_key)
    first = User.find(morning.fetch("seats").first.fetch("user"))
    second = User.find(afternoon.fetch("seats").first.fetch("user"))
    am_id = morning.fetch("event_post")
    pm_id = afternoon.fetch("event_post")
    expect(personal_event_ids(first) & [am_id, pm_id]).to eq([am_id])
    expect(personal_event_ids(second) & [am_id, pm_id]).to eq([pm_id])
    expect(upcoming_event_ids(first) & [am_id, pm_id]).to eq([am_id])
    expect(upcoming_event_ids(second) & [am_id, pm_id]).to eq([pm_id])

    sign_in(first)
    post "/library-roster", params: { operation: "offer_swap", offered: morning_key }
    expect(response).to have_http_status(:see_other)
    offer = LibraryRosterStore.read(LibraryRosterStore.members).last.offers.keys.fetch(0)
    sign_in(second)
    post "/library-roster", params: { operation: "claim_offer", id: offer, wanted: afternoon_key }
    expect(response).to have_http_status(:see_other)
    expect(personal_event_ids(first) & [am_id, pm_id]).to eq([pm_id])
    expect(personal_event_ids(second) & [am_id, pm_id]).to eq([am_id])
    expect(upcoming_event_ids(first) & [am_id, pm_id]).to eq([pm_id])
    expect(upcoming_event_ids(second) & [am_id, pm_id]).to eq([am_id])

    sign_in(admin)
    post "/library-roster", params: { operation: "close_day", day: saturday }
    expect(response).to have_http_status(:see_other)
    expect(personal_event_ids(first) & [am_id, pm_id]).to be_empty
    expect(personal_event_ids(second) & [am_id, pm_id]).to be_empty
  end

  it "keeps a future volunteer in their month and protects the booking from a stale calendar block" do
    sign_in(librarian)
    month = saturday[0, 7]
    get "/library-roster", params: { month: month, fragment: "1" }
    page = Nokogiri::HTML5(response.body)
    expect(page.css('nav[aria-label="Roster views"] a').map(&:text).map(&:strip)).to eq(["Calendar", "Availability", "My shifts", "Swaps"])
    expect(page.at_css(".el-roster__volunteer")).to be_present
    post "/library-roster", params: { operation: "volunteer", shift: "#{saturday}/Morning", period: "Morning", day: saturday, advance: "1", view: "calendar", month: month }
    expect(response).to have_http_status(:see_other)
    expect(response.location).to include("month=#{month}")
    post "/library-roster", params: { operation: "block", day: saturday, calendar_toggle: "1" }
    expect(response).to have_http_status(:bad_request)
    get "/library-roster", params: { view: "shifts", fragment: "1" }
    expect(response.body).to include("Withdraw sign-up", Date.iso8601(saturday).strftime("%-d %B"))
  end

  it "lets an ordinary librarian view the roster and rejects their scheduling request" do
    sign_in(librarian)
    get "/library-roster.json"
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["html"]).to include("Library roster")
    get "/library-roster"
    expect(response).to have_http_status(:ok)
    post "/library-roster", params: { operation: "schedule", day: saturday, weeks: 1 }
    expect(response).to have_http_status(:forbidden)
    expect(LibraryRosterStore.read(LibraryRosterStore.members).last.sessions).to be_empty
  end

  it "exports rostered shifts as CSV only for roster managers" do
    sign_in(admin)
    post "/library-roster", params: { operation: "manual_schedule", day: saturday, period: "Morning", user: librarian.id.to_s }
    expect(response).to have_http_status(:see_other)

    get "/library-roster/export.csv"
    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq("text/csv")
    expect(response.body).to include("date,shift,username", "#{saturday},Morning,#{librarian.username}")

    sign_in(librarian)
    get "/library-roster/export.csv"
    expect(response).to have_http_status(:forbidden)
  end

  it "lets managers manually schedule and remove librarians, and librarians propose direct swaps" do
    other = Fabricate(:user)
    librarians.add(other)
    sunday = (Date.iso8601(saturday) + 1).iso8601

    sign_in(admin)
    post "/library-roster", params: { operation: "manual_schedule", day: saturday, period: "Morning", user: librarian.id.to_s }
    post "/library-roster", params: { operation: "manual_schedule", day: sunday, period: "Morning", user: other.id.to_s }
    expect(response).to have_http_status(:see_other)

    sign_in(librarian)
    post "/library-roster", params: { operation: "propose_swap", offered: "#{saturday}/Morning", target: "#{other.id}|#{sunday}/Morning" }
    expect(response).to have_http_status(:see_other)

    sign_in(other)
    swap_id = LibraryRosterStore.read(LibraryRosterStore.members).last.swaps.keys.first
    expect(swap_id).to be_present
    requests = roster_messages(other, "Library shift swap request")
    expect(requests.count).to eq(1)
    expect(requests.first.first_post.raw).to include(librarian.username, "/library-roster#swap-#{swap_id}")
    post "/library-roster", params: { operation: "accept_swap", id: swap_id }
    expect(response).to have_http_status(:see_other)

    roster = LibraryRosterStore.read(LibraryRosterStore.members).last
    expect(roster.sessions.dig("#{saturday}/Morning", "seats").map { |s| s["user"] }).to include(other.id.to_s)
    expect(roster.sessions.dig("#{sunday}/Morning", "seats").map { |s| s["user"] }).to include(librarian.id.to_s)

    sign_in(admin)
    post "/library-roster", params: { operation: "assign_seat", shift: "#{saturday}/Morning", seat: 0, user: "" }
    expect(response).to have_http_status(:see_other)
    expect(LibraryRosterStore.read(LibraryRosterStore.members).last.sessions.dig("#{saturday}/Morning", "seats").first["user"]).to be_nil
  end

  it "serves Ember JSON fragments without inline scripts and preserves canonical URLs and fragments" do
    sign_in(admin)
    get "/library-roster.json", params: { view: "manage", tool: "import" }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["html"]).to include("Library roster")
    expect(response.parsed_body["html"]).not_to include("<script")
    expect(response.parsed_body["url"]).to eq("/library-roster?tool=import&view=manage").or eq("/library-roster?view=manage&tool=import")

    post "/library-roster/history.json", params: { csv: "date,shift,username\n2020-01-04,Morning,#{librarian.username}\n" }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["url"]).to start_with("/library-roster?")
    expect(response.parsed_body["url"]).not_to include("/library-roster/history")

    post "/library-roster/history.json", params: { csv: "date,shift,username\n2020-01-04,Morning,#{librarian.username}\n", commit_import: "yes" }
    expect(response).to have_http_status(:see_other)
    expect(response.location).to include("/library-roster.json?view=manage&tool=workload")
    get URI.parse(response.location).request_uri
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["url"]).to end_with("#workload")
  end

  def schedule_shift(day, period, user)
    post "/library-roster", params: { operation: "manual_schedule", day: day, period: period, user: user.id.to_s }
    expect(response).to have_http_status(:see_other)
  end

  def open_swap_offer(owner, offered, auto_accept: "0")
    sign_in(owner)
    params = { operation: "offer_swap", offered: offered }
    params[:auto_accept] = auto_accept if auto_accept
    post "/library-roster?view=swaps", params: params
    expect(response).to have_http_status(:see_other)
    stored_roster.offers.keys.fetch(0)
  end

  def stored_roster
    LibraryRosterStore.read(LibraryRosterStore.members).last
  end

  def seats_for(key)
    stored_roster.sessions.dig(key, "seats").map { |seat| seat["user"] }
  end

  def two_librarian_shifts
    other = Fabricate(:user)
    librarians.add(other)
    sunday = (Date.iso8601(saturday) + 1).iso8601
    sign_in(admin)
    schedule_shift(saturday, "Morning", librarian)
    schedule_shift(sunday, "Morning", other)
    { other: other, offered: "#{saturday}/Morning", wanted: "#{sunday}/Morning" }
  end

  it "renders an open swap request and messages the offer owner once when requested" do
    ctx = two_librarian_shifts
    offer_id = open_swap_offer(librarian, ctx[:offered])

    sign_in(ctx[:other])
    get "/library-roster", params: { view: "swaps", fragment: "1" }
    page = Nokogiri::HTML5(response.body)
    expect(page.text).to include("Open swaps", "Offered by #{librarian.username}", "Request swap")
    expect(page.at_css("a.el-roster__tab-swaps sup")&.text).to eq("1")
    form = page.css("form").find { |candidate| candidate.at_css('input[name="operation"][value="claim_offer"]') }
    expect(form).to be_present
    expect(form["action"]).to include("view=swaps")
    expect(form.at_css('select[name="wanted"]').css("option").map { |option| option["value"] }).to include(ctx[:wanted])

    2.times do
      post "/library-roster?view=swaps", params: { operation: "claim_offer", id: offer_id, wanted: ctx[:wanted] }
      expect(response).to have_http_status(:see_other)
      expect(response.location).to include("view=swaps")
    end
    roster = stored_roster
    swap_id = roster.swaps.keys.fetch(0)
    expect(roster.swaps.fetch(swap_id)).to include(
      "from" => ctx[:other].id.to_s,
      "to" => librarian.id.to_s,
      "offered" => ctx[:wanted],
      "wanted" => ctx[:offered],
    )
    messages = roster_messages(librarian, "Library shift swap request")
    expect(messages.count).to eq(1)
    expect(messages.first.first_post.raw).to include(ctx[:other].username, "/library-roster#swap-#{swap_id}")
    expect(roster_messages(ctx[:other], "Library shift swap request")).to be_empty

    get "/library-roster", params: { view: "swaps", fragment: "1" }
    expect(response.body).to include("Your request is awaiting confirmation.")
    expect(response.body).not_to include('value="claim_offer"')
    expect(response.body).not_to include('value="volunteer_offer"')
    expect(Nokogiri::HTML5(response.body).at_css("a.el-roster__tab-swaps sup")).to be_nil
  end

  it "shows the offer owner a swap confirmation card and moves both shifts when accepted" do
    ctx = two_librarian_shifts
    offer_id = open_swap_offer(librarian, ctx[:offered])
    sign_in(ctx[:other])
    post "/library-roster?view=swaps", params: { operation: "claim_offer", id: offer_id, wanted: ctx[:wanted] }
    swap_id = stored_roster.swaps.keys.fetch(0)

    sign_in(librarian)
    get "/library-roster", params: { view: "swaps", fragment: "1" }
    card = Nokogiri::HTML5(response.body).at_css("#swap-#{swap_id}")
    expect(card).to be_present
    expect(card.text).to include("Swap request from #{ctx[:other].username}", "Accept swap", "Decline")

    post "/library-roster?view=swaps", params: { operation: "accept_swap", id: swap_id }
    expect(response).to have_http_status(:see_other)
    expect(seats_for(ctx[:offered])).to include(ctx[:other].id.to_s)
    expect(seats_for(ctx[:wanted])).to include(librarian.id.to_s)
    expect(stored_roster.offers).to be_empty
    expect(stored_roster.swaps).to be_empty

    sign_in(ctx[:other])
    get "/library-roster", params: { view: "swaps", fragment: "1" }
    expect(response.body).to include("Swap accepted by #{librarian.username}", "You gave", "You took", "Dismiss")
    notice = stored_roster.swap_notices.fetch(ctx[:other].id.to_s).fetch(0)
    post "/library-roster?view=swaps", params: { operation: "dismiss_swap_notice", id: notice["id"] }
    expect(response).to have_http_status(:see_other)
    expect(stored_roster.swap_notices[ctx[:other].id.to_s]).to be_nil
  end

  it "declines a swap request silently and leaves the offer open" do
    ctx = two_librarian_shifts
    offer_id = open_swap_offer(librarian, ctx[:offered])
    sign_in(ctx[:other])
    post "/library-roster?view=swaps", params: { operation: "claim_offer", id: offer_id, wanted: ctx[:wanted] }
    swap_id = stored_roster.swaps.keys.fetch(0)

    sign_in(librarian)
    post "/library-roster?view=swaps", params: { operation: "decline_swap", id: swap_id }
    expect(response).to have_http_status(:see_other)
    expect(stored_roster.swaps).to be_empty
    expect(stored_roster.offers.keys).to eq([offer_id])
    expect(stored_roster.swap_notices).to be_empty

    sign_in(ctx[:other])
    get "/library-roster", params: { view: "swaps", fragment: "1" }
    expect(response.body).not_to include("Swap declined by")
  end

  it "withdraws a swap request and shows the offer owner a withdrawal notice" do
    ctx = two_librarian_shifts
    offer_id = open_swap_offer(librarian, ctx[:offered])
    sign_in(ctx[:other])
    post "/library-roster?view=swaps", params: { operation: "claim_offer", id: offer_id, wanted: ctx[:wanted] }
    swap_id = stored_roster.swaps.keys.fetch(0)

    post "/library-roster?view=swaps", params: { operation: "cancel_swap", id: swap_id }
    expect(response).to have_http_status(:see_other)

    sign_in(librarian)
    get "/library-roster", params: { view: "swaps", fragment: "1" }
    expect(response.body).to include("Swap request withdrawn by #{ctx[:other].username}", "Your shift", "They offered")
  end

  it "withdraws an open offer and shows pending requesters it closed" do
    ctx = two_librarian_shifts
    offer_id = open_swap_offer(librarian, ctx[:offered])
    sign_in(ctx[:other])
    post "/library-roster?view=swaps", params: { operation: "claim_offer", id: offer_id, wanted: ctx[:wanted] }

    sign_in(librarian)
    post "/library-roster?view=swaps", params: { operation: "withdraw_offer", id: offer_id }
    expect(response).to have_http_status(:see_other)
    expect(stored_roster.offers).to be_empty
    expect(stored_roster.swaps).to be_empty

    sign_in(ctx[:other])
    get "/library-roster", params: { view: "swaps", fragment: "1" }
    expect(response.body).to include("Swap offer withdrawn by #{librarian.username}", "You asked for")
  end

  it "offers swapless volunteering to an eligible librarian with no matching shift and messages the owner" do
    volunteer = Fabricate(:user)
    librarians.add(volunteer)
    offered = "#{saturday}/Morning"
    sign_in(admin)
    schedule_shift(saturday, "Morning", librarian)
    offer_id = open_swap_offer(librarian, offered)

    sign_in(volunteer)
    get "/library-roster", params: { view: "swaps", fragment: "1" }
    page = Nokogiri::HTML5(response.body)
    expect(page.text).to include("Open swaps", "Offered by #{librarian.username}", "No matching shift to swap.", "Volunteer without a swap")
    expect(page.at_css("a.el-roster__tab-swaps sup")&.text).to eq("1")
    form = page.css("form").find { |candidate| candidate.at_css('input[name="operation"][value="volunteer_offer"]') }
    expect(form).to be_present
    expect(form["action"]).to include("view=swaps")

    post "/library-roster?view=swaps", params: { operation: "volunteer_offer", id: offer_id }
    expect(response).to have_http_status(:see_other)
    expect(response.location).to include("view=swaps")
    roster = stored_roster
    swap_id = roster.swaps.keys.fetch(0)
    expect(roster.swaps.fetch(swap_id)).to include(
      "volunteer" => true,
      "from" => volunteer.id.to_s,
      "to" => librarian.id.to_s,
      "wanted" => offered,
      "offer_id" => offer_id,
    )
    expect(seats_for(offered)).to include(librarian.id.to_s)
    messages = roster_messages(librarian, "Library shift volunteer request")
    expect(messages.count).to eq(1)
    expect(messages.first.first_post.raw).to include(volunteer.username, "without a swap", "/library-roster#swap-#{swap_id}")
    expect(roster_messages(volunteer, "Library shift volunteer request")).to be_empty

    get "/library-roster", params: { view: "swaps", fragment: "1" }
    expect(response.body).to include("Volunteer request sent.", "Your request is awaiting confirmation.")
    expect(Nokogiri::HTML5(response.body).at_css("a.el-roster__tab-swaps sup")).to be_nil
  end

  it "shows the owner a volunteer confirmation card and accepts a swapless volunteer" do
    volunteer = Fabricate(:user)
    librarians.add(volunteer)
    offered = "#{saturday}/Morning"
    sign_in(admin)
    schedule_shift(saturday, "Morning", librarian)
    offer_id = open_swap_offer(librarian, offered)
    sign_in(volunteer)
    post "/library-roster?view=swaps", params: { operation: "volunteer_offer", id: offer_id }
    swap_id = stored_roster.swaps.keys.fetch(0)

    sign_in(librarian)
    get "/library-roster", params: { view: "swaps", fragment: "1" }
    card = Nokogiri::HTML5(response.body).at_css("#swap-#{swap_id}")
    expect(card).to be_present
    expect(card.text).to include("Volunteer request from #{volunteer.username}", "No shift in return", "Accept volunteer", "Decline")

    post "/library-roster?view=swaps", params: { operation: "accept_swap", id: swap_id }
    expect(response).to have_http_status(:see_other)
    expect(seats_for(offered)).to include(volunteer.id.to_s)
    expect(seats_for(offered)).not_to include(librarian.id.to_s)
    expect(stored_roster.offers).to be_empty
    expect(stored_roster.swaps).to be_empty
    get "/library-roster", params: { view: "swaps", fragment: "1" }
    expect(response.body).to include("Volunteer accepted. Shift updated.")

    sign_in(volunteer)
    get "/library-roster", params: { view: "swaps", fragment: "1" }
    expect(response.body).to include("Volunteer accepted by #{librarian.username}", "You took")

    sign_in(admin)
    get "/library-roster", params: { view: "manage", tool: "swap_history", fragment: "1" }
    expect(response.body).to include("Requested to volunteer", "Accepted volunteer")
  end

  it "declines a volunteer request silently" do
    volunteer = Fabricate(:user)
    librarians.add(volunteer)
    offered = "#{saturday}/Morning"
    sign_in(admin)
    schedule_shift(saturday, "Morning", librarian)
    offer_id = open_swap_offer(librarian, offered)
    sign_in(volunteer)
    post "/library-roster?view=swaps", params: { operation: "volunteer_offer", id: offer_id }
    swap_id = stored_roster.swaps.keys.fetch(0)

    sign_in(librarian)
    post "/library-roster?view=swaps", params: { operation: "decline_swap", id: swap_id }
    expect(response).to have_http_status(:see_other)
    expect(stored_roster.swaps).to be_empty
    expect(stored_roster.offers.keys).to eq([offer_id])
    expect(stored_roster.swap_notices).to be_empty

    sign_in(volunteer)
    get "/library-roster", params: { view: "swaps", fragment: "1" }
    expect(response.body).not_to include("Volunteer request declined by")
  end

  it "rejects an open swap silently and hides it only for that librarian" do
    ctx = two_librarian_shifts
    other_viewer = Fabricate(:user)
    librarians.add(other_viewer)
    offer_id = open_swap_offer(librarian, ctx[:offered])

    sign_in(ctx[:other])
    get "/library-roster", params: { view: "swaps", fragment: "1" }
    expect(response.body).to include("Offered by #{librarian.username}", "Reject swap")
    expect(Nokogiri::HTML5(response.body).at_css("a.el-roster__tab-swaps sup")&.text).to eq("1")
    post "/library-roster?view=swaps", params: { operation: "reject_offer", id: offer_id }
    expect(response).to have_http_status(:see_other)
    expect(stored_roster.offers.keys).to eq([offer_id])
    expect(stored_roster.offers.fetch(offer_id)["rejected_by"]).to eq([ctx[:other].id.to_s])
    expect(stored_roster.swap_notices).to be_empty

    get "/library-roster", params: { view: "swaps", fragment: "1" }
    expect(response.body).not_to include("Offered by #{librarian.username}")
    expect(Nokogiri::HTML5(response.body).at_css("a.el-roster__tab-swaps sup")).to be_nil

    sign_in(other_viewer)
    get "/library-roster", params: { view: "swaps", fragment: "1" }
    expect(response.body).to include("Offered by #{librarian.username}")
    expect(Nokogiri::HTML5(response.body).at_css("a.el-roster__tab-swaps sup")&.text).to eq("1")
  end

  it "notifies the offer owner when every eligible librarian rejects the offer" do
    ctx = two_librarian_shifts
    offer_id = open_swap_offer(librarian, ctx[:offered])

    sign_in(ctx[:other])
    post "/library-roster?view=swaps", params: { operation: "reject_offer", id: offer_id }
    expect(response).to have_http_status(:see_other)

    messages = roster_messages(librarian, "No librarian can take your library shift")
    expect(messages.count).to eq(1)
    expect(messages.first.first_post.raw).to include("/library-roster#swap-#{offer_id}", "rejected the offer")

    sign_in(librarian)
    get "/library-roster", params: { view: "swaps", fragment: "1" }
    expect(response.body).to include("No one can take your swap", "Everyone eligible to swap or volunteer has rejected this offer.")
  end

  it "lets a librarian volunteer immediately when an open offer auto-accepts" do
    volunteer = Fabricate(:user)
    librarians.add(volunteer)
    offered = "#{saturday}/Morning"
    sign_in(admin)
    schedule_shift(saturday, "Morning", librarian)
    offer_id = open_swap_offer(librarian, offered, auto_accept: "1")

    sign_in(volunteer)
    post "/library-roster?view=swaps", params: { operation: "volunteer_offer", id: offer_id }
    expect(response).to have_http_status(:see_other)
    expect(response.location).to include("view=swaps")
    expect(seats_for(offered)).to include(volunteer.id.to_s)
    expect(seats_for(offered)).not_to include(librarian.id.to_s)
    expect(stored_roster.offers).to be_empty
    expect(stored_roster.swaps).to be_empty
    get "/library-roster", params: { view: "swaps", fragment: "1" }
    expect(response.body).to include("You volunteered for the shift.")

    sign_in(librarian)
    get "/library-roster", params: { view: "swaps", fragment: "1" }
    expect(response.body).to include("Shift covered by #{volunteer.username}", "You gave", "No shift in return")
  end

  it "does not offer guest volunteers as direct swap targets" do
    sign_in(admin)
    post "/library-roster", params: { operation: "add_guest", name: "River" }
    expect(response).to have_http_status(:see_other)
    guest_id = stored_roster.guests.key("River")
    sunday = (Date.iso8601(saturday) + 1).iso8601
    schedule_shift(saturday, "Morning", librarian)
    post "/library-roster", params: { operation: "manual_schedule", day: sunday, period: "Morning", user: guest_id }
    expect(response).to have_http_status(:see_other)

    sign_in(librarian)
    get "/library-roster", params: { view: "shifts", swap: "#{saturday}/Morning", fragment: "1" }
    expect(response.body).not_to include('id="direct-swap-target"')
  end
end
