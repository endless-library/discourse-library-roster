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

  it "renders the roster, persists assignments and revises the same calendar reply on closure" do
    sign_in(admin)
    get "/library-roster"
    expect(response).to have_http_status(:ok)

    post "/library-roster", params: { operation: "schedule", day: saturday, weeks: 1 }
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

  it "lets an ordinary librarian view the roster and rejects their scheduling request" do
    sign_in(librarian)
    get "/library-roster"
    expect(response).to have_http_status(:ok)
    post "/library-roster", params: { operation: "schedule", day: saturday, weeks: 1 }
    expect(response).to have_http_status(:forbidden)
    expect(LibraryRosterStore.read(LibraryRosterStore.members).last.sessions).to be_empty
  end
end
