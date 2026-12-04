# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Library roster" do
  fab!(:librarians) { Fabricate(:group) }
  fab!(:librarian) { Fabricate(:user) }
  fab!(:admin)
  fab!(:calendar) { Fabricate(:post, raw: "[calendar]\n[/calendar]") }

  before do
    SiteSetting.discourse_events_enabled = true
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

  it "renders the roster, persists assignments and revises the same calendar reply on closure" do
    sign_in(admin)
    get "/library-roster"
    expect(response).to have_http_status(:ok)

    publish_schedule
    expect(response).to have_http_status(:see_other)
    sessions = LibraryRosterStore.read(LibraryRosterStore.members).last.sessions
    expect(sessions.size).to eq(4)
    morning = Post.find(sessions.fetch("#{saturday}/Morning").fetch("post"))
    expect(morning.topic_id).to eq(calendar.topic_id)
    expect(morning.raw).to include("@#{librarian.username}", "[date=#{saturday}")
    expect {
      post "/library-roster", params: { operation: "close_day", day: saturday }
    }.not_to change { calendar.topic.posts.count }
    expect(response).to have_http_status(:see_other)
    expect(morning.reload.raw).to include("Library closed")
  end

  it "saves a librarian’s pairing and rejects self-pairing or someone outside the group" do
    partner = Fabricate(:user)
    librarians.add(partner)
    sign_in(librarian)
    post "/library-roster", params: { operation: "partner_preference", partner_mode: "only", partner_id: partner.id }
    expect(response).to have_http_status(:see_other)
    get "/library-roster", params: { panel: "preferences" }
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Only with #{partner.username}")
    [librarian, admin].each do |invalid|
      post "/library-roster", params: { operation: "partner_preference", partner_mode: "prefer", partner_id: invalid.id }
      expect(response).to have_http_status(:bad_request)
    end
    expect(LibraryRosterStore.read(LibraryRosterStore.members).last.preference(librarian.id.to_s)["partner_id"]).to eq(partner.id.to_s)
  end

  it "lets managers roster a guest by name" do
    sign_in(librarian)
    post "/library-roster", params: { operation: "add_guest", name: "River" }
    expect(response).to have_http_status(:forbidden)
    sign_in(admin)
    post "/library-roster", params: { operation: "add_guest", name: "River" }
    expect(response).to have_http_status(:see_other)
    get "/library-roster", params: { panel: "guests" }
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("River")
    publish_schedule
    roster = LibraryRosterStore.read(LibraryRosterStore.members).last
    shift = roster.sessions.fetch("#{saturday}/Morning")
    post_text = Post.find(shift.fetch("post")).raw
    expect(post_text).to include("River")
    expect(post_text).not_to include("@River")
    newcomer = Fabricate(:user)
    librarians.add(newcomer)
    post "/library-roster", params: { operation: "link_guest", guest: roster.guests.key("River"), account: newcomer.id }
    expect(response).to have_http_status(:see_other)
    expect(LibraryRosterStore.read(LibraryRosterStore.members).last.guests).to be_empty
  end

  it "lets an ordinary librarian view the roster and rejects their scheduling request" do
    sign_in(librarian)
    get "/library-roster"
    expect(response).to have_http_status(:ok)
    post "/library-roster", params: { operation: "schedule", day: saturday, weeks: 1 }
    expect(response).to have_http_status(:forbidden)
    expect(LibraryRosterStore.read(LibraryRosterStore.members).last.sessions).to be_empty
  end
end
